import { expect, test } from "bun:test"
import { execFileSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("accepted plans start a fresh execution session; archived roots survive index rebuild", async () => {
  await withSessionDaemon(async ({ ws, home, snapshot, request, prompt, restart, modelInputs }) => {
    await snapshot("session.create", { session_id: "planning" })
    await request("mode.set", { mode: "plan" }, "mode.changed")
    await prompt("investigate")
    const accepted = await request("plan.implement", { plan: "Change only the filter" }, "turn.accepted")
    expect(accepted.session_id).not.toBe("planning")
    for (let i = 0; i < 100 && !modelInputs.at(-1)?.some(item => String(item.content).includes("Change only the filter")); i++) await Bun.sleep(20)
    const messages = modelInputs.at(-1)!.filter(item => item.role === "user")
    expect(messages.map(item => item.content)).toEqual(["Implement this approved plan:\n\nChange only the filter"])
    expect((await snapshot("session.attach", { session_id: accepted.session_id })).payload.mode).toBe("ask")
    const env = { ...process.env, PYLON_HOME: home, PYLON_SOCK: join(home, "..", "daemon.sock") }
    const cli = (...args: string[]) => execFileSync(cliBinary, args, { cwd: ws, env, encoding: "utf8" })
    cli("archive", "planning")
    rmSync(join(home, "sessions/index.json"))
    await restart()
    expect(cli("session", "list", "--json")).not.toContain("planning")
    expect(JSON.parse(cli("session", "list", "--archived", "--json"))[0].id).toBe("planning")
    cli("session", "unarchive", "planning")
    expect(cli("session", "list", "--json")).toContain("planning")
  })
}, 30_000)

test("native review targets the chosen tree, reads callers, and headless search returns structured output", async () => {
  const root = mkdtempSync("/tmp/pylon-workflows-"), home = join(root, "home"), ws = join(root, "ws")
  mkdirSync(home); mkdirSync(ws)
  const env = { ...process.env, PYLON_HOME: home, PYLON_SOCK: join(root, "socket"), HOME: root }
  const bindir = join(root, "bin"), barrier = join(root, "barrier"), pidFile = join(root, "git.pid")
  mkdirSync(bindir)
  const realGit = Bun.which("git")!
  writeFileSync(join(bindir, "git"), [
    "#!/bin/sh", 'command=""', 'skip=0',
    'for arg in "$@"; do',
    '  if [ "$skip" = 1 ]; then skip=0; continue; fi',
    '  if [ "$arg" = "-c" ]; then skip=1; continue; fi',
    '  command="$arg"; break',
    'done',
    'if [ -f "$GIT_BARRIER" ] && [ "$command" = "$(cat "$GIT_BARRIER")" ]; then',
    '  echo $$ > "$GIT_PID_FILE"', '  exec sleep 60', 'fi', 'exec "$REAL_GIT" "$@"',
  ].join("\n"), { mode: 0o755 })
  const daemonEnv = { ...env, PATH: bindir + ":" + process.env.PATH, GIT_BARRIER: barrier, GIT_PID_FILE: pidFile, REAL_GIT: realGit }
  const requests: Array<{ tools: Array<{ name?: string; type: string }>; text?: { format?: { schema?: unknown } }; input: Array<{ content?: string; output?: string }> }> = []
  const schema = { type: "object", properties: { ok: { type: "boolean" } }, required: ["ok"], additionalProperties: false }
  const finding = { priority: "P1", path: "feature", line: 1, message: "Check caller" }
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as typeof requests[number]
    requests.push(body)
    const events: unknown[] = []
    if (body.tools.some(t => t.name === "review_search") && !body.input.at(-1)?.output) {
      events.push({ type: "response.output_item.done", item: { type: "function_call", id: "fc", call_id: "c", name: "review_search", arguments: '{"query":"caller-marker","extra":"ignored"}' } })
    } else {
      const answer = body.tools.some(t => t.name === "review_search") ? ["```json", JSON.stringify({ summary: "Done", findings: [finding], extra: true }), "```"].join("\n") : '{"ok":true}'
      if (body.tools.some(t => t.type === "web_search")) {
        events.push({ type: "response.output_item.done", item: { type: "web_search_call", action: { query: "docs lookup" } } })
        events.push({ type: "response.output_item.done", item: { type: "message", content: [{ text: answer, annotations: [{ type: "url_citation", url: "https://example.com/docs" }] }] } })
      } else events.push({ type: "response.output_text.delta", delta: answer })
    }
    events.push({ type: "response.completed", response: {} })
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  const cli = async (...args: string[]) => {
    const p = Bun.spawn([cliBinary, ...args], { cwd: ws, env: daemonEnv, stdout: "pipe", stderr: "pipe" })
    const [out, err, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited])
    return { out, err, code }
  }
  const git = (...args: string[]) => execFileSync("git", args, { cwd: ws, encoding: "utf8" }).trim()
  try {
    writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "fixture", model: "mock", base_url: mock.url.origin }))
    git("init", "-q", "-b", "base"); git("config", "user.email", "test@example.com"); git("config", "user.name", "Test")
    writeFileSync(join(ws, "caller"), "caller-marker original\n")
    git("add", "."); git("commit", "-qm", "base"); git("switch", "-qc", "feature")
    writeFileSync(join(ws, "feature"), "feature-one\n"); git("add", "."); git("commit", "-qm", "one")
    const first = git("rev-parse", "HEAD")
    writeFileSync(join(ws, "caller"), "caller-marker two\n"); git("commit", "-qam", "two")
    for (const [flag, ref, marker] of [["--commit", first, "original"], ["--base", "base", "two"]] as const) {
      const reply = await cli("review", flag, ref, "--json")
      expect(reply.err).toBe("")
      expect(JSON.parse(reply.out).findings).toEqual([finding])
      const items = requests.at(-1)!.input
      expect(items[0]?.content).toContain("+feature-one")
      expect(items.at(-1)?.output).toContain("caller-marker " + marker)
    }
    const clean = JSON.parse((await cli("review", "--uncommitted", "--json")).out)
    expect(clean.findings).toEqual([])
    expect(clean.summary).toBe("No workspace changes.")
    writeFileSync(join(ws, "change"), "uncommitted marker\n")
    const uncommitted = JSON.parse((await cli("review", "--uncommitted", "--json")).out)
    expect(uncommitted.findings).toEqual([finding])
    expect(requests.at(-1)!.input[0]?.content).toContain("uncommitted marker")
    const socket = new DaemonClient({ homeDir: home, socketPath: env.PYLON_SOCK, workspace: ws, autoSpawn: false })
    try {
      await socket.connect()
      const snap = socket.waitForEvent(e => e.type === "session.snapshot")
      socket.createSession("Review interruption", "review-interrupt")
      await snap
      for (const command of ["diff", "grep"]) {
        writeFileSync(barrier, command)
        socket.send("review.run", { target: "uncommitted" })
        for (let i = 0; i < 250 && !existsSync(pidFile); i++) await Bun.sleep(20)
        const pid = Number(readFileSync(pidFile, "utf8"))
        const idle = socket.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 1500)
        socket.send("stream.interrupt", {})
        await idle
        expect(() => process.kill(-pid, 0)).toThrow()
        rmSync(pidFile)
      }
      rmSync(barrier)
    } finally { socket.close() }
    expect((await cli("review", "--typo")).code).not.toBe(0)
    expect((await cli("review", "--commit", "missing")).code).not.toBe(0)
    writeFileSync(join(ws, "schema.json"), JSON.stringify(schema))
    const sessionJournals = () => readdirSync(join(home, "sessions")).filter(name => name.endsWith(".jsonl")).sort()
    const before = sessionJournals()
    const run = await cli("exec", "--ephemeral", "--output-schema", "schema.json", "-o", "last.json", "--search", "check docs")
    expect(run.code).toBe(0)
    expect(JSON.parse(run.out)).toEqual({ ok: true })
    expect(run.err).toContain("docs lookup")
    expect(run.err).toContain("https://example.com/docs")
    expect(readFileSync(join(ws, "last.json"), "utf8")).toBe('{"ok":true}')
    expect(requests.at(-1)?.text?.format?.schema).toEqual(schema)
    expect(sessionJournals()).toEqual(before)
  } finally {
    const pid = env.PYLON_SOCK + ".pid"
    if (existsSync(pid)) {
      process.kill(Number(readFileSync(pid, "utf8")), "SIGTERM")
      for (let i = 0; i < 100 && existsSync(pid); i++) await Bun.sleep(25)
    }
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 30_000)
