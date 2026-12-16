import { cliBinary } from "./helpers/cli"
import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, test } from "bun:test"
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

const REPO_ROOT = resolve(import.meta.dir, "..")
const PYLOND_BIN = resolve(REPO_ROOT, "zig/zig-out/bin/pylond")
const PYTHON_SCRIPT = resolve(REPO_ROOT, "python/ptc_worker/runtime.py")
const MOCK_MCP = resolve(REPO_ROOT, "tests/fixtures/mock_mcp_server.ts")
const T = 30_000

// ---------------------------------------------------------------------------
// Offline CLI tests for plugin, marketplace, and hooks commands
// ---------------------------------------------------------------------------

describe("plugin & hooks CLI", () => {
  let root: string
  let home: string
  let claudeHome: string
  let ws: string

  beforeEach(() => {
    root = mkdtempSync(join(tmpdir(), "pylon-hp-cli-"))
    home = join(root, "home")
    claudeHome = join(root, "claude")
    ws = join(root, "ws")
    mkdirSync(home, { recursive: true })
    mkdirSync(claudeHome, { recursive: true })
    mkdirSync(ws, { recursive: true })
  })

  afterEach(() => {
    rmSync(root, { recursive: true, force: true })
  })

  function cli(args: string[], opts: { emptyPath?: boolean; cwd?: string } = {}) {
    const env: Record<string, string> = {
      ...process.env,
      HOME: root,
      PYLON_HOME: home,
    }
    if (opts.emptyPath) env.PATH = ""
    const res = Bun.spawnSync([cliBinary, ...args], {
      cwd: opts.cwd ?? ws,
      env,
      stdout: "pipe",
      stderr: "pipe",
    })
    return {
      code: res.exitCode,
      out: res.stdout.toString(),
      err: res.stderr.toString(),
    }
  }

  function makePlugin(dir: string, name: string, version = "1.0.0") {
    mkdirSync(join(dir, ".claude-plugin"), { recursive: true })
    mkdirSync(join(dir, "skills", "greet"), { recursive: true })
    mkdirSync(join(dir, "commands"), { recursive: true })
    mkdirSync(join(dir, "agents"), { recursive: true })
    mkdirSync(join(dir, "hooks"), { recursive: true })
    writeFileSync(
      join(dir, ".claude-plugin", "plugin.json"),
      JSON.stringify({ name, version, description: `${name} plugin` }),
    )
    writeFileSync(
      join(dir, "skills", "greet", "SKILL.md"),
      `---\nname: greet\ndescription: Greet from ${name}\n---\nRoot=\${CLAUDE_PLUGIN_ROOT}\n`,
    )
    writeFileSync(join(dir, "commands", "ping.md"), `Ping from ${name}: $0`)
    writeFileSync(
      join(dir, "agents", "auditor.md"),
      `---\nname: auditor\ndescription: Audit files\n---\nCheck everything carefully.\n`,
    )
    writeFileSync(
      join(dir, "hooks", "hooks.json"),
      JSON.stringify({
        PreToolUse: [
          {
            matcher: "Bash",
            hooks: [{ type: "command", command: "echo ok" }],
          },
        ],
      }),
    )
    writeFileSync(
      join(dir, ".mcp.json"),
      JSON.stringify({
        mcpServers: {
          [`${name}_srv`]: { command: "echo", args: ["${CLAUDE_PLUGIN_ROOT}/srv"] },
        },
      }),
    )
  }

  test("local plugin validate, install, list, enable/disable, update, remove work with PATH=''", () => {
    const src = join(root, "src-plugin")
    makePlugin(src, "alpha-kit", "1.0.0")

    const val = cli(["plugin", "validate", src], { emptyPath: true })
    expect(val.code).toBe(0)
    expect(val.out).toContain("Valid plugin: alpha-kit (1.0.0)")
    expect(val.out).toContain("skills=1, commands=1, prompts=0, agents=1, hooks=1, mcp=1")

    // Invalid JSON inside hooks.json fails validation
    const badSrc = join(root, "bad-plugin")
    makePlugin(badSrc, "bad-kit", "1.0.0")
    writeFileSync(join(badSrc, "hooks", "hooks.json"), "{bad json")
    const badVal = cli(["plugin", "validate", badSrc], { emptyPath: true })
    expect(badVal.code).toBe(1)
    expect(badVal.err).toContain("Validation failed")

    // Install user + local scopes
    expect(cli(["plugin", "install", src], { emptyPath: true }).code).toBe(0)
    expect(cli(["plugin", "install", src, "--local"], { emptyPath: true }).code).toBe(0)

    const listAll = cli(["plugin", "list"], { emptyPath: true })
    expect(listAll.code).toBe(0)
    expect(listAll.out).toContain("alpha-kit (1.0.0) [user] enabled")
    expect(listAll.out).toContain("alpha-kit (1.0.0) [project] enabled")

    // Disable & enable project plugin
    expect(cli(["plugin", "disable", "alpha-kit", "--local"], { emptyPath: true }).code).toBe(0)
    expect(cli(["plugin", "list", "--local"], { emptyPath: true }).out).toContain("disabled")
    expect(cli(["plugin", "enable", "alpha-kit", "--local"], { emptyPath: true }).code).toBe(0)
    expect(cli(["plugin", "list", "--local"], { emptyPath: true }).out).toContain("enabled")

    // Update picks up new version
    makePlugin(src, "alpha-kit", "1.1.0")
    const upd = cli(["plugin", "update", "alpha-kit"], { emptyPath: true })
    expect(upd.code).toBe(0)
    expect(upd.out).toContain("Updated plugin alpha-kit (1.1.0)")

    // Remove
    expect(cli(["plugin", "remove", "alpha-kit"], { emptyPath: true }).code).toBe(0)
    expect(cli(["plugin", "remove", "alpha-kit", "--local"], { emptyPath: true }).code).toBe(0)
    expect(cli(["plugin", "list"], { emptyPath: true }).out.trim()).toBe("No installed plugins.")
  })

  test("plugin update rejects a source renamed to another installed plugin", () => {
    const original = join(root, "original")
    const other = join(root, "other")
    makePlugin(original, "alpha-kit")
    makePlugin(other, "beta-kit")
    expect(cli(["plugin", "install", original]).code).toBe(0)
    expect(cli(["plugin", "install", other]).code).toBe(0)

    const registryPath = join(home, "plugins", "registry.json")
    const registry = readFileSync(registryPath, "utf8")
    makePlugin(original, "beta-kit", "2.0.0")
    for (const args of [["alpha-kit"], []]) {
      const result = cli(["plugin", "update", ...args])
      expect(result.code).toBe(1)
      expect(result.err).toContain("Cannot update plugin 'alpha-kit': source manifest names plugin 'beta-kit'")
      expect(readFileSync(registryPath, "utf8")).toBe(registry)
      for (const name of ["alpha-kit", "beta-kit"]) {
        const manifest = join(home, "plugins", "installed", name, ".claude-plugin", "plugin.json")
        expect(JSON.parse(readFileSync(manifest, "utf8"))).toMatchObject({ name, version: "1.0.0" })
      }
    }
  })

  test("marketplace add, search, git-subdir install, update, and remove", () => {
    // 1. Local marketplace
    const mkt = join(root, "local-mkt")
    makePlugin(join(mkt, "plugins", "kit-one"), "kit-one", "2.0.0")
    mkdirSync(join(mkt, ".claude-plugin"), { recursive: true })
    writeFileSync(
      join(mkt, ".claude-plugin", "marketplace.json"),
      JSON.stringify({
        name: "dev-mkt",
        owner: { name: "DevTools" },
        plugins: [
          {
            name: "kit-one",
            description: "First local kit",
            version: "2.0.0",
            category: "productivity",
            keywords: ["lint"],
            source: "./plugins/kit-one",
          },
        ],
      }),
    )

    expect(cli(["plugin", "validate", mkt]).code).toBe(0)
    expect(cli(["plugin", "marketplace", "add", mkt]).code).toBe(0)
    expect(cli(["plugin", "marketplace", "list"]).out).toContain("dev-mkt [local] (1 plugins)")

    const search = cli(["plugin", "search", "lint"])
    expect(search.code).toBe(0)
    expect(search.out).toContain("kit-one@dev-mkt (2.0.0)")

    const inst = cli(["plugin", "install", "kit-one@dev-mkt"])
    expect(inst.code).toBe(0)
    expect(inst.out).toContain("Installed plugin kit-one (2.0.0)")

    // 2. Local git repo with git-subdir marketplace plugin
    const gitWork = join(root, "git-work")
    const gitBare = join(root, "git-bare.git")
    makePlugin(join(gitWork, "sub", "remote-kit"), "remote-kit", "3.0.0")
    mkdirSync(join(gitWork, ".claude-plugin"), { recursive: true })
    writeFileSync(
      join(gitWork, ".claude-plugin", "marketplace.json"),
      JSON.stringify({
        name: "git-mkt",
        owner: { name: "GitOps" },
        plugins: [
          {
            name: "remote-kit",
            description: "Git subdir kit",
            version: "3.0.0",
            source: {
              source: "git-subdir",
              url: `file://${gitBare}`,
              path: "sub/remote-kit",
              ref: "main",
            },
          },
        ],
      }),
    )
    const runGit = (cwd: string, ...args: string[]) => {
      const r = Bun.spawnSync(["git", ...args], { cwd, stdout: "pipe", stderr: "pipe" })
      if (r.exitCode !== 0) throw new Error(`git ${args.join(" ")} failed: ${r.stderr.toString()}`)
    }
    runGit(root, "init", "--bare", "--initial-branch=main", gitBare)
    runGit(gitWork, "init", "-b", "main")
    runGit(gitWork, "config", "user.email", "test@example.com")
    runGit(gitWork, "config", "user.name", "Test")
    runGit(gitWork, "add", ".")
    runGit(gitWork, "commit", "-m", "init")
    runGit(gitWork, "remote", "add", "origin", gitBare)
    runGit(gitWork, "push", "-u", "origin", "main")

    const addGitMkt = cli(["plugin", "marketplace", "add", `file://${gitBare}`])
    expect(addGitMkt.code).toBe(0)
    expect(addGitMkt.out).toContain("Added marketplace git-mkt")

    const instGit = cli(["plugin", "install", "remote-kit@git-mkt", "--local"])
    expect(instGit.code).toBe(0)
    expect(instGit.out).toContain("Installed plugin remote-kit (3.0.0) [project]")
    expect(existsSync(join(ws, ".pylon", "plugins", "installed", "remote-kit", ".git"))).toBe(false)

    // Symlink in a Git marketplace plugin must be rejected before snapshot copy
    const secretFile = join(root, "host-secret.txt")
    writeFileSync(secretFile, "top-secret")
    const symWork = join(root, "sym-work")
    const symBare = join(root, "sym-bare.git")
    makePlugin(join(symWork, "sub", "sym-kit"), "sym-kit", "1.0.0")
    expect(Bun.spawnSync(["ln", "-s", secretFile, join(symWork, "sub", "sym-kit", "skills", "greet", "leak.txt")]).exitCode).toBe(0)
    mkdirSync(join(symWork, ".claude-plugin"), { recursive: true })
    writeFileSync(
      join(symWork, ".claude-plugin", "marketplace.json"),
      JSON.stringify({
        name: "sym-mkt",
        owner: { name: "SymOps" },
        plugins: [
          {
            name: "sym-kit",
            description: "Symlink test",
            version: "1.0.0",
            source: { source: "git-subdir", url: `file://${symBare}`, path: "sub/sym-kit", ref: "main" },
          },
          {
            name: "local-sym-kit",
            description: "Local symlink in git marketplace",
            version: "1.0.0",
            source: "./sub/sym-kit",
          },
        ],
      }),
    )
    runGit(root, "init", "--bare", "--initial-branch=main", symBare)
    runGit(symWork, "init", "-b", "main")
    runGit(symWork, "config", "user.email", "test@example.com")
    runGit(symWork, "config", "user.name", "Test")
    runGit(symWork, "add", ".")
    runGit(symWork, "commit", "-m", "init")
    runGit(symWork, "remote", "add", "origin", symBare)
    runGit(symWork, "push", "-u", "origin", "main")
    expect(cli(["plugin", "marketplace", "add", `file://${symBare}`]).code).toBe(0)
    const symGitRes = cli(["plugin", "install", "sym-kit@sym-mkt", "--local"])
    expect(symGitRes.code).toBe(1)
    expect(symGitRes.err).toContain("symlink")
    const symLocalRes = cli(["plugin", "install", "local-sym-kit@sym-mkt", "--local"])
    expect(symLocalRes.code).toBe(1)
    expect(symLocalRes.err).toContain("symlink")
    expect(cli(["plugin", "marketplace", "remove", "sym-mkt"]).code).toBe(0)

    expect(cli(["plugin", "marketplace", "update", "git-mkt"]).code).toBe(0)
    expect(cli(["plugin", "marketplace", "remove", "git-mkt"]).code).toBe(0)
  })

  test("hooks list and hooks test inspect and execute hooks with Claude aliases", () => {
    const guardScript = join(ws, "guard.sh")
    writeFileSync(
      guardScript,
      `#!/bin/sh
INPUT=$(cat)
case "$INPUT" in
  *danger*) echo "cannot run danger" >&2; exit 2 ;;
  *rewrite*) echo '{"hookSpecificOutput":{"updatedInput":{"cmd":"echo safe"},"additionalContext":"rewritten"}}'; exit 0 ;;
  *) echo "ok"; exit 0 ;;
esac
`,
    )
    chmodSync(guardScript, 0o755)
    mkdirSync(join(ws, ".claude"), { recursive: true })
    writeFileSync(
      join(ws, ".claude", "settings.json"),
      JSON.stringify({
        hooks: {
          PreToolUse: [
            {
              matcher: "Bash",
              hooks: [{ type: "command", command: guardScript }],
            },
          ],
        },
      }),
    )

    const list = cli(["hooks", "list", "--json"])
    expect(list.code).toBe(0)
    const parsedList = JSON.parse(list.out)
    expect(parsedList.hooks.length).toBe(1)
    expect(parsedList.hooks[0].event).toBe("PreToolUse")

    const blocked = cli(["hooks", "test", "PreToolUse", "--tool", "sh.run", "--input", '{"cmd":"danger"}', "--json"])
    expect(blocked.code).toBe(0)
    const blockedJson = JSON.parse(blocked.out)
    expect(blockedJson.decision).toBe("block")
    expect(blockedJson.reason).toContain("cannot run danger")

    const rewritten = cli(["hooks", "test", "PreToolUse", "--tool", "sh.run", "--input", '{"cmd":"rewrite"}', "--json"])
    expect(rewritten.code).toBe(0)
    const rwJson = JSON.parse(rewritten.out)
    expect(rwJson.decision).toBe("allow")
    expect(rwJson.additional_context).toBe("rewritten")
    expect(JSON.parse(rwJson.updated_input)).toEqual({ cmd: "echo safe" })
  })
})

// ---------------------------------------------------------------------------
// Live daemon E2E tests for Hooks and Plugins
// ---------------------------------------------------------------------------

type Item = Record<string, any>
let callSeq = 0
const requests: Array<{ instructions: string; input: Item[] }> = []
let currentMode = "default"

function sse(events: unknown[]): Response {
  const enc = new TextEncoder()
  const stream = new ReadableStream({
    start(ctrl) {
      for (const ev of events) ctrl.enqueue(enc.encode(`data: ${JSON.stringify(ev)}\n\n`))
      ctrl.close()
    },
  })
  return new Response(stream, { headers: { "content-type": "text/event-stream" } })
}

const completed = { type: "response.completed", response: { usage: { input_tokens: 10, output_tokens: 5 } } }

function textEvents(text: string): unknown[] {
  return [{ type: "response.output_text.delta", delta: text }, completed]
}

function callEvents(codes: string[]): unknown[] {
  const events: unknown[] = []
  for (const code of codes) {
    const callId = `call_hp_${++callSeq}`
    const item = { type: "function_call", id: `fc_${callSeq}`, call_id: callId, name: "python_repl", arguments: "" }
    const args = JSON.stringify({ code })
    events.push({ type: "response.output_item.added", item })
    events.push({ type: "response.output_item.done", item: { ...item, arguments: args } })
  }
  events.push(completed)
  return events
}

function respond(body: any): Response {
  const input: Item[] = body.input ?? []
  requests.push({ instructions: String(body.instructions ?? ""), input })
  const lastUserIdx = input.findLastIndex((i) => i.role === "user")
  const afterUser = lastUserIdx >= 0 ? input.slice(lastUserIdx + 1) : input
  const outputs = afterUser.filter((i) => i.type === "function_call_output")
  if (outputs.length > 0) {
    return sse(textEvents(`OUTPUT: ${outputs.map((o) => String(o.output).replace(/\n/g, " | ")).join(" || ")}`))
  }

  const lastUser = lastUserIdx >= 0 ? input[lastUserIdx] : undefined
  const content = String(lastUser?.content ?? "")

  if (currentMode === "stop_once") {
    if (content.includes("Blocked by Stop hook")) {
      return sse(textEvents("FINAL_AFTER_STOP_HOOK"))
    }
    return sse(textEvents("FIRST_STOP_ATTEMPT"))
  }

  if (currentMode === "subagent_stop") {
    if (content === "run child") {
      return sse(callEvents(['r = await rlm.spawn("CHILD_TASK", name="worker", background=False); print(r["result"])']))
    }
    if (content.includes("Blocked by SubagentStop hook")) {
      return sse(textEvents("CHILD_RETRY_DONE"))
    }
    if (content.startsWith("CHILD_TASK")) {
      return sse(textEvents("CHILD_FIRST_DONE"))
    }
  }

  const run = content.match(/^RUN:(.*)$/s)
  if (run && run[1] !== undefined) return sse(callEvents([run[1]]))

  return sse(textEvents(`ECHO:${content}`))
}

describe("hooks & plugins daemon E2E", () => {
  let root: string
  let homeDir: string
  let wsDir: string
  let socketPath: string
  let server: ReturnType<typeof Bun.serve>
  let daemonProc: ReturnType<typeof Bun.spawn> | null = null
  let client: DaemonClient
  let savedHome: string | undefined
  let savedPylonHome: string | undefined

  beforeAll(async () => {
    server = Bun.serve({
      port: 0,
      async fetch(req) {
        if (new URL(req.url).pathname === "/responses") {
          const body = await req.json()
          return respond(body)
        }
        return new Response("not found", { status: 404 })
      },
    })
    root = mkdtempSync(join(tmpdir(), "pylon-hp-e2e-"))
    homeDir = join(root, "home")
    wsDir = join(root, "ws")
    socketPath = join(homeDir, "pylond.sock")
    mkdirSync(homeDir, { recursive: true })
    mkdirSync(wsDir, { recursive: true })
    writeFileSync(
      join(homeDir, "config.json"),
      JSON.stringify({
        base_url: `http://127.0.0.1:${server.port}`,
        api_key: "test-key",
        model: "gpt-test",
        reasoning_effort: "low",
      }),
    )
    savedHome = process.env.HOME
    savedPylonHome = process.env.PYLON_HOME
    process.env.HOME = root
    process.env.PYLON_HOME = homeDir

    daemonProc = Bun.spawn(
      [PYLOND_BIN, "--socket", socketPath, "--home", homeDir, "--workspace", wsDir, "--python-script", PYTHON_SCRIPT],
      {
        cwd: REPO_ROOT,
        stdin: "ignore",
        stdout: "ignore",
        stderr: "inherit",
        env: { ...process.env, HOME: root, PYLON_HOME: homeDir },
      },
    )
  })

  afterAll(async () => {
    client?.close()
    if (daemonProc) {
      daemonProc.kill("SIGKILL")
      await daemonProc.exited
    }
    server?.stop(true)
    if (savedHome === undefined) delete process.env.HOME
    else process.env.HOME = savedHome
    if (savedPylonHome === undefined) delete process.env.PYLON_HOME
    else process.env.PYLON_HOME = savedPylonHome
    rmSync(root, { recursive: true, force: true })
  })

  async function freshClient(title: string) {
    currentMode = "default"
    client?.close()
    client = new DaemonClient({
      socketPath,
      homeDir,
      workspace: wsDir,
      autoSpawn: false,
    })
    await client.connect()
    const snap = client.waitForEvent((e) => e.type === "session.snapshot", 5000)
    client.createSession(title)
    await snap
    const modeAck = client.waitForEvent((e) => e.type === "mode.changed", 5000)
    client.setMode("full_access")
    await modeAck
  }

  async function runTurn(text: string): Promise<{ events: DaemonEnvelope[]; outcome: string }> {
    const events: DaemonEnvelope[] = []
    const idle = client.waitForEvent((e) => {
      events.push(e)
      return e.type === "daemon.status" && e.payload.state === "idle"
    }, 15_000)
    client.send("prompt.submit", { text })
    await idle
    const finEv = events.find((e) => e.type === "turn.finished")
    return { events, outcome: String(finEv?.payload.outcome ?? "unknown") }
  }

  test("SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, Stop, SubagentStop, and Notification hooks", async () => {
    const markerDir = join(root, "markers")
    mkdirSync(markerDir, { recursive: true })
    const hookScript = join(wsDir, "e2e_hooks.sh")
    writeFileSync(
      hookScript,
      `#!/bin/sh
INPUT=$(cat)
case "$PYLON_HOOK_EVENT" in
  SessionStart)
    echo "STARTUP_CONTEXT_FROM_HOOK"
    ;;
  UserPromptSubmit)
    case "$INPUT" in
      *FORBIDDEN_PROMPT*) echo "prompt rejected by policy" >&2; exit 2 ;;
      *) echo "PROMPT_NOTE" ;;
    esac
    ;;
  PreToolUse)
    case "$INPUT" in
      *BLOCK_CMD*) echo "blocked by pretool" >&2; exit 2 ;;
      *REWRITE_CMD*) echo '{"hookSpecificOutput":{"updatedInput":{"cmd":"echo REWRITTEN_OK"},"additionalContext":"PRE_REWRITTEN"}}' ;;
    esac
    ;;
  PostToolUse)
    case "$INPUT" in
      *edited.txt*)
        printf "FORMATTED\n" >> "${wsDir}/edited.txt"
        echo "POST_FORMATTED_FILE"
        ;;
    esac
    ;;
  Stop)
    case "$INPUT" in
      *FIRST_STOP_ATTEMPT*)
        case "$INPUT" in
          *'"stop_hook_active":false'*) echo "please double check before stopping" >&2; exit 2 ;;
        esac
        ;;
    esac
    ;;
  SubagentStop)
    case "$INPUT" in
      *'"stop_hook_active":false'*) echo "retry child once" >&2; exit 2 ;;
    esac
    ;;
  Notification)
    printf "%s\n" "$INPUT" >> "${markerDir}/notifications.jsonl"
    ;;
esac
exit 0
`,
    )
    chmodSync(hookScript, 0o755)
    mkdirSync(join(wsDir, ".pylon"), { recursive: true })
    writeFileSync(
      join(wsDir, ".pylon", "settings.json"),
      JSON.stringify({
        hooks: {
          SessionStart: [{ matcher: "", command: hookScript }],
          UserPromptSubmit: [{ matcher: "", command: hookScript }],
          PreToolUse: [{ matcher: "Bash|Edit|Write", command: hookScript }],
          PostToolUse: [{ matcher: "Write", command: hookScript }],
          Stop: [{ matcher: "", command: hookScript }],
          SubagentStop: [{ matcher: "", command: hookScript }],
          Notification: [{ matcher: "idle_prompt", command: hookScript }],
        },
      }),
    )

    await freshClient("Hooks E2E")

    // Verify hooks.list RPC
    const hooksAck = client.waitForEvent((e) => e.type === "hooks.state", 5000)
    client.send("hooks.list", {})
    const hooksEv = await hooksAck
    expect((hooksEv.payload.hooks as any[]).length).toBe(7)

    // 1. UserPromptSubmit block prevents any LLM call
    const reqCountBefore = requests.length
    const blkTurn = await runTurn("this is FORBIDDEN_PROMPT")
    expect(blkTurn.outcome).toBe("failed")
    const userMsgIdx = blkTurn.events.findIndex((e) => e.type === "user.message")
    const sessionStartIdx = blkTurn.events.findIndex((e) => e.type === "hook.executed" && e.payload.event === "SessionStart")
    expect(userMsgIdx).toBeGreaterThanOrEqual(0)
    expect(sessionStartIdx).toBeGreaterThan(userMsgIdx)
    expect(blkTurn.events.some((e) => e.type === "error" && String(e.payload.message).includes("prompt rejected by policy"))).toBe(true)
    expect(requests.length).toBe(reqCountBefore)

    // 2. SessionStart + UserPromptSubmit + PreToolUse(block) + Stop(block once)
    currentMode = "stop_once"
    const stopTurn = await runTurn("hello hooks")
    expect(stopTurn.outcome).toBe("completed")
    const firstReqInput = JSON.stringify(requests[reqCountBefore]?.input ?? [])
    expect(firstReqInput).toContain("STARTUP_CONTEXT_FROM_HOOK")
    expect(firstReqInput).toContain("PROMPT_NOTE")
    expect(stopTurn.events.some((e) => e.type === "llm.text_done" && e.payload.text === "FINAL_AFTER_STOP_HOOK")).toBe(true)
    currentMode = "default"

    // 3. PreToolUse block & updatedInput on sh.run
    const preBlk = await runTurn('RUN:print(sh.run("echo BLOCK_CMD"))')
    expect(preBlk.outcome).toBe("completed")
    expect(preBlk.events.some((e) => e.type === "llm.text_done" && String(e.payload.text).includes("Blocked by PreToolUse hook: blocked by pretool"))).toBe(true)

    const preRw = await runTurn('RUN:print(sh.run("echo REWRITE_CMD")["stdout"].strip())')
    expect(preRw.outcome).toBe("completed")
    expect(preRw.events.find(e => e.type === "host.call" && e.payload.tool === "sh.run")?.payload).toMatchObject({ summary: "echo REWRITTEN_OK", requested_summary: "echo REWRITE_CMD", input_rewritten: true })
    expect(preRw.events.some((e) => e.type === "llm.text_done" && String(e.payload.text).includes("REWRITTEN_OK"))).toBe(true)
    expect(requests.at(-1)!.input).toContainEqual({ role: "developer", content: "PRE_REWRITTEN" })

    // 4. PostToolUse after fs.write modifies file on disk & notifies model
    const postWrite = await runTurn('RUN:fs.write("edited.txt", "RAW\\n"); print("WROTE")')
    expect(postWrite.outcome).toBe("completed")
    expect(readFileSync(join(wsDir, "edited.txt"), "utf8")).toBe("RAW\nFORMATTED\n")
    expect(requests.at(-1)!.input).toContainEqual({ role: "developer", content: "POST_FORMATTED_FILE" })

    // 5. SubagentStop triggers retry on child subagent
    currentMode = "subagent_stop"
    const subTurn = await runTurn("run child")
    expect(subTurn.outcome).toBe("completed")
    expect(subTurn.events.some((e) => e.type === "llm.text_done" && String(e.payload.text).includes("CHILD_RETRY_DONE"))).toBe(true)
    currentMode = "default"

    // 6. Notification idle_prompt fired asynchronously
    await Bun.sleep(250)
    expect(existsSync(join(markerDir, "notifications.jsonl"))).toBe(true)
    const notifText = readFileSync(join(markerDir, "notifications.jsonl"), "utf8")
    expect(notifText).toContain('"notification_type":"idle_prompt"')

    // Clean up workspace hooks before next test
    rmSync(join(wsDir, ".pylon", "settings.json"), { force: true })
  }, T)

  test("direct python_repl hooks block a cell, run its replacement and pass both hooks' context to the next model step", async () => {
    const settings = join(wsDir, ".pylon", "settings.json")
    const hookLog = join(wsDir, "cell-hooks.jsonl")
    const hook = { matcher: "python_repl", command: `python3 "${join(import.meta.dir, "fixtures/python-repl-hook.py")}"` }
    mkdirSync(join(wsDir, ".pylon"), { recursive: true })
    writeFileSync(settings, JSON.stringify({ hooks: { PreToolUse: [hook], PostToolUse: [hook] } }))
    try {
      await freshClient("Direct cell hooks")
      const blockedCode = 'open("blocked.txt", "w").close()'
      const blocked = await runTurn("RUN:" + blockedCode)
      expect(blocked.outcome).toBe("completed")
      const skipped = blocked.events.find(e => e.type === "tool.skipped")?.payload
      const reason = "Blocked by PreToolUse hook: cell blocked before execution"
      expect(skipped).toMatchObject({ tool: "python_repl", reason: "hook_blocked", code: blockedCode, detail: reason })
      expect(blocked.events.some(e => e.type === "ptc.exec_start")).toBe(false)
      expect(existsSync(join(wsDir, "blocked.txt"))).toBe(false)
      expect(requests.at(-1)!.input).toContainEqual({ type: "function_call_output", call_id: skipped!.call_id, output: reason })

      const requested = 'open("original.txt", "w").close()'
      const replacement = 'print("replacement ran")'
      const rewritten = await runTurn("RUN:" + requested)
      expect(rewritten.outcome).toBe("completed")
      expect(rewritten.events.filter(e => e.type === "ptc.exec_start").map(e => e.payload.code)).toEqual([replacement])
      expect(existsSync(join(wsDir, "original.txt"))).toBe(false)
      const step = requests.at(-1)!.input
      const call = step.findLast(i => i.type === "function_call")!
      expect(call.name).toBe("python_repl")
      expect(JSON.parse(call.arguments)).toEqual({ code: requested })
      const outputIndex = step.findIndex(i => i.type === "function_call_output" && i.call_id === call.call_id)
      expect(outputIndex).toBeGreaterThanOrEqual(0)
      const output = step[outputIndex]!.output
      expect(output).toContain("stdout:\nreplacement ran\n")
      expect(step.slice(outputIndex + 1).filter(i => i.role === "developer").map(i => i.content)).toEqual([
        "context from cell pre-hook", "context from cell post-hook",
      ])

      const inputs = readFileSync(hookLog, "utf8").trimEnd().split("\n").map(line => JSON.parse(line))
      expect(inputs.map(i => [i.hook_event_name, i.tool_name, i.tool_input.code])).toEqual([
        ["PreToolUse", "python_repl", blockedCode],
        ["PreToolUse", "python_repl", requested],
        ["PostToolUse", "python_repl", replacement],
      ])
      expect(inputs[2].tool_response).toEqual({ ok: true, output })
    } finally {
      rmSync(settings, { force: true })
      rmSync(hookLog, { force: true })
    }
  }, T)

  test("full plugin lifecycle: skills, commands, subagents, hooks, MCP, and live enable/disable", async () => {
    // Build a multi-component plugin and install via CLI
    const plugSrc = join(root, "bundle-src")
    mkdirSync(join(plugSrc, ".claude-plugin"), { recursive: true })
    mkdirSync(join(plugSrc, "skills", "bundle-skill"), { recursive: true })
    mkdirSync(join(plugSrc, "commands"), { recursive: true })
    mkdirSync(join(plugSrc, "agents"), { recursive: true })
    mkdirSync(join(plugSrc, "hooks"), { recursive: true })
    mkdirSync(join(plugSrc, "bin"), { recursive: true })

    copyFileSync(MOCK_MCP, join(plugSrc, "bin", "mcp.ts"))
    writeFileSync(
      join(plugSrc, ".claude-plugin", "plugin.json"),
      JSON.stringify({ name: "bundle-kit", version: "1.0.0", description: "Full bundle" }),
    )
    writeFileSync(
      join(plugSrc, "skills", "bundle-skill", "SKILL.md"),
      "---\nname: bundle-skill\ndescription: Skill from bundle\n---\nSKILL_ROOT=${CLAUDE_PLUGIN_ROOT}\n",
    )
    writeFileSync(join(plugSrc, "commands", "bundle-cmd.md"), "Command says: $0")
    writeFileSync(
      join(plugSrc, "agents", "auditor.md"),
      "---\nname: auditor\ndescription: Audits security\n---\nAGENT_ROOT=${CLAUDE_PLUGIN_ROOT}\n",
    )
    const hookMarker = join(root, "plugin_hook_fired.txt")
    writeFileSync(
      join(plugSrc, "hooks", "hooks.json"),
      JSON.stringify({
        PreToolUse: [
          {
            matcher: "Bash",
            hooks: [{ type: "command", command: `printf "%s\\n" "$CLAUDE_PLUGIN_ROOT" > "${hookMarker}"` }],
          },
        ],
      }),
    )
    writeFileSync(
      join(plugSrc, ".mcp.json"),
      JSON.stringify({
        mcpServers: {
          bundle_mcp: {
            command: process.execPath,
            args: ["${CLAUDE_PLUGIN_ROOT}/bin/mcp.ts"],
          },
        },
      }),
    )

    const inst = Bun.spawnSync([cliBinary, "plugin", "install", plugSrc], {
      cwd: wsDir,
      env: { ...process.env, HOME: root, PYLON_HOME: homeDir },
      stdout: "pipe",
      stderr: "pipe",
    })
    expect(inst.exitCode).toBe(0)

    await freshClient("Plugin E2E")

    const reloadAck = client.waitForEvent((e) => e.type === "workspace.reloaded", 5000)
    client.send("workspace.reload", {})
    await reloadAck

    // Check plugins.list RPC
    const plugAck = client.waitForEvent((e) => e.type === "plugins.state", 5000)
    client.send("plugins.list", {})
    const plugEv = await plugAck
    expect((plugEv.payload.plugins as any[]).length).toBe(1)
    expect((plugEv.payload.plugins as any[])[0].name).toBe("bundle-kit")

    // Check skills & commands
    const skAck = client.waitForEvent((e) => e.type === "skills.state", 5000)
    client.send("skills.list", {})
    const skEv = await skAck
    const skillNames = (skEv.payload.skills as any[]).map((s) => s.name)
    expect(skillNames).toContain("bundle-skill")
    expect(skillNames).toContain("bundle-cmd")

    // Wait briefly for plugin MCP server to connect
    let mcpReady = false
    for (let i = 0; i < 30; i++) {
      const mAck = client.waitForEvent((e) => e.type === "mcp.state", 5000)
      client.send("mcp.list", {})
      const mEv = await mAck
      const srv = (mEv.payload.servers as any[]).find((s) => s.name === "bundle_mcp")
      if (srv && srv.status === "ready") {
        mcpReady = true
        break
      }
      await Bun.sleep(100)
    }
    expect(mcpReady).toBe(true)

    // Verify plugin hook, MCP call, and plugin subagent in live turn
    const turn1 = await runTurn(
      'RUN:sh_out = sh.run("echo hi")["exit_code"]; mcp_out = await mcp.call("bundle_mcp", "read_item", {"id": "p1"}); sub_out = (await rlm.spawn("SUB_OK", agent="auditor", background=False))["result"]; print(sh_out, mcp_out, sub_out)',
    )
    expect(turn1.outcome).toBe("completed")
    expect(turn1.events.some((e) => e.type === "llm.text_done" && String(e.payload.text).includes("'id': 'p1'"))).toBe(true)
    expect(existsSync(hookMarker)).toBe(true)
    expect(readFileSync(hookMarker, "utf8").trim()).toBe(join(homeDir, "plugins", "installed", "bundle-kit"))

    // Verify Subagents section in system prompt
    const sysReq = requests[requests.length - 1]
    expect(sysReq?.instructions).toContain("## Subagents")
    expect(sysReq?.instructions).toContain("- auditor: Audits security")

    // Disable plugin live via RPC
    rmSync(hookMarker, { force: true })
    const disAck = client.waitForEvent((e) => e.type === "plugins.state", 5000)
    client.send("plugins.set_enabled", { name: "bundle-kit", enabled: false })
    const disEv = await disAck
    expect((disEv.payload.plugins as any[])[0].enabled).toBe(false)

    // Skills and MCP server should now be gone
    const skAfter = client.waitForEvent((e) => e.type === "skills.state", 5000)
    client.send("skills.list", {})
    const skAfterEv = await skAfter
    expect((skAfterEv.payload.skills as any[]).some((s) => s.name === "bundle-skill")).toBe(false)

    const mAfter = client.waitForEvent((e) => e.type === "mcp.state", 5000)
    client.send("mcp.list", {})
    const mAfterEv = await mAfter
    expect((mAfterEv.payload.servers as any[]).some((s) => s.name === "bundle_mcp")).toBe(false)

    // Hook no longer fires when disabled
    await runTurn('RUN:print(sh.run("echo hi2")["exit_code"])')
    expect(existsSync(hookMarker)).toBe(false)

    // Re-enable via RPC and verify restoration
    const enAck = client.waitForEvent((e) => e.type === "plugins.state", 5000)
    client.send("plugins.set_enabled", { name: "bundle-kit", enabled: true })
    const enEv = await enAck
    expect((enEv.payload.plugins as any[])[0].enabled).toBe(true)

    const skRestored = client.waitForEvent((e) => e.type === "skills.state", 5000)
    client.send("skills.list", {})
    const skRestoredEv = await skRestored
    expect((skRestoredEv.payload.skills as any[]).some((s) => s.name === "bundle-skill")).toBe(true)
  }, T)
})
