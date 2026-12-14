import { cliBinary } from "./helpers/cli"
import { afterEach, beforeEach, expect, test } from "bun:test"
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, readlinkSync, renameSync, symlinkSync, rmSync, statSync, unlinkSync, writeFileSync } from "node:fs"
import { isAbsolute, join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { McpServerInfo, SkillSummary } from "./helpers/protocol"

const repo = resolve(import.meta.dir, "..")
let root: string
let home: string
let source: string

beforeEach(() => {
  root = mkdtempSync("/tmp/pylon-manage-")
  home = join(root, "home")
  source = join(root, "my kit")
  mkdirSync(home)
})

afterEach(() => rmSync(root, { recursive: true, force: true }))

function config() {
  return JSON.parse(readFileSync(join(home, "config.json"), "utf8"))
}

function cli(...args: string[]) {
  return cliAt(root, ...args)
}

function cliAt(cwd: string, ...args: string[]) {
  const result = Bun.spawnSync([cliBinary, ...args], {
    cwd,
    env: { ...process.env, PYLON_HOME: home },
    stdout: "pipe",
    stderr: "pipe",
  })
  return { code: result.exitCode, out: result.stdout.toString(), err: result.stderr.toString() }
}

function fixture() {
  const skill = join(source, "skills", "review")
  mkdirSync(skill, { recursive: true })
  writeFileSync(join(skill, "SKILL.md"), "# Review code\nUse the checklist.\n")
  writeFileSync(join(skill, "checklist.txt"), "check changes")
  mkdirSync(join(source, "prompts"))
  writeFileSync(join(source, "prompts", "summarize.md"), "Summarize $ARGUMENTS")
}

test("public CLI manages stdio and HTTP servers, preserves user settings and passes child args verbatim", () => {
  const settings = { model: "my-model", skills: { visibility: { review: "off" } }, mcp_trust: { "ws::example": {} } }
  writeFileSync(join(home, "config.json"), JSON.stringify(settings))
  expect(cli("--help").out).toContain("mcp <add|list|get|remove>")
  expect(cli("mcp", "--help").out).toContain("CHILD=SOURCE")
  const add = cli("mcp", "add", "local_1", "--env", "TOKEN=LAB_TOKEN", "--", "node", "--help", "a b", "")
  expect(add.code).toBe(0)
  expect(add.out).toContain("pylon-agent daemon restart")
  expect(config().mcpServers.local_1).toEqual({ type: "stdio", command: "node", args: ["--help", "a b", ""], env: { TOKEN: "${LAB_TOKEN}" } })
  expect(statSync(join(home, "config.json")).mode & 0o777).toBe(0o600)
  expect(cli("mcp", "add", "local_1", "--", "false").code).toBe(1)
  const remote = cli("mcp", "add", "local_1", "--force", "--url", "http://localhost:3000/mcp",
    "--bearer-token-env-var", "HTTP_TOKEN", "--header", "X-Api-Key: example-key")
  expect(remote.code).toBe(0)
  expect(config().mcpServers.local_1).toEqual({
    type: "http", url: "http://localhost:3000/mcp", headers: { authorization: "Bearer ${HTTP_TOKEN}", "x-api-key": "example-key" },
  })
  expect(cli("mcp", "list").out.trim()).toBe("local_1: http")
  const details = cli("mcp", "get", "local_1")
  expect(details.out).toContain("Bearer ${HTTP_TOKEN}")
  expect(details.out).not.toContain("example-key")
  expect(cli("mcp", "remove", "local_1").code).toBe(0)
  expect(cli("mcp", "get", "local_1").code).toBe(1)
  expect(config()).toEqual({ ...settings, mcpServers: {} })
})

test("invalid add options and broken user config leave existing bytes intact", () => {
  const path = join(home, "config.json")
  writeFileSync(path, '{"keep":true}')
  for (const args of [
    ["add", "BadName", "--", "node"], ["add", "missing", "--"], ["add", "bad", "--env", "CHILD=not valid", "--", "node"],
    ["add", "bad", "--url", "file:///tmp/a"], ["add", "bad", "--url", "https://test", "--", "node"],
    ["add", "bad", "--bearer-token-env-var", "X", "--header", "Authorization: literal", "--url", "https://test"],
  ]) expect(cli("mcp", ...args).code).toBe(1)
  expect(readFileSync(path, "utf8")).toBe('{"keep":true}')
  for (const raw of ["{", "null", '{"mcpServers":42}']) {
    writeFileSync(path, raw)
    expect(cli("mcp", "add", "new", "--", "node").code).toBe(1)
    expect(readFileSync(path, "utf8")).toBe(raw)
  }
  writeFileSync(path, "{}")
  expect(cli("mcp", "add", "__proto__", "--", "node").code).toBe(0)
  expect(Object.hasOwn(config().mcpServers, "__proto__")).toBe(true)
  expect(cli("mcp", "remove", "__proto__").code).toBe(0)
  expect(config()).toEqual({ mcpServers: {} })
})

test("local package snapshots support updates, collisions, user replacements and offline removal", () => {
  fixture()
  expect(cli("package", "install", "./my kit").code).toBe(0)
  expect(cli("package", "list").out).toContain(source)
  const asset = join(home, "skills/review/checklist.txt")
  const prompt = join(home, "prompts/summarize.md")
  expect(readFileSync(asset, "utf8")).toBe("check changes")
  writeFileSync(join(source, "skills/review/checklist.txt"), "new checklist")
  rmSync(join(source, "prompts/summarize.md"))
  writeFileSync(join(source, "prompts/next.md"), "# Next")
  const next = join(home, "prompts/next.md")
  writeFileSync(next, "my own prompt")
  expect(cli("package", "update", source).err).toContain("already exists")
  expect(readFileSync(asset, "utf8")).toBe("check changes")
  expect(existsSync(prompt)).toBe(true)
  unlinkSync(next)
  expect(cli("package", "update").code).toBe(0)
  expect(readFileSync(asset, "utf8")).toBe("new checklist")
  expect(existsSync(prompt)).toBe(false)
  expect(readFileSync(next, "utf8")).toBe("# Next")
  rmSync(source, { recursive: true })
  expect(cli("package", "update", source).code).toBe(1)
  unlinkSync(next)
  writeFileSync(next, "local replacement")
  expect(cli("package", "remove", source).out).toContain("Kept locally replaced entry")
  expect(readFileSync(next, "utf8")).toBe("local replacement")
  expect(existsSync(asset)).toBe(false)
  expect(cli("package", "list").out).toContain("No installed")
})

test("--local installs movable project snapshots, updates from their source and leaves user packages alone", () => {
  fixture()
  const before = join(root, "before"), after = join(root, "after")
  mkdirSync(before)
  renameSync(source, join(before, "kit"))
  expect(cliAt(before, "package", "install", "./kit").code).toBe(0)
  expect(cliAt(before, "package", "list", "--local").out).toContain("No installed")
  expect(cliAt(before, "package", "install", "--local", "./kit").code).toBe(0)
  renameSync(before, after)
  const local = (...args: string[]) => cliAt(after, "package", ...args, "--local")
  const prompt = join(after, ".pylon/prompts/summarize.md")
  expect(isAbsolute(readlinkSync(prompt))).toBe(false)
  expect(isAbsolute(readlinkSync(join(after, ".pylon/skills/review")))).toBe(false)
  expect(local("list").out.split("\n")[0]).toBe("./kit")
  expect(readFileSync(prompt, "utf8")).toBe("Summarize $ARGUMENTS")
  writeFileSync(join(after, "kit/prompts/summarize.md"), "New version")
  expect(local("update").code).toBe(0)
  expect(readFileSync(prompt, "utf8")).toBe("New version")
  expect(readFileSync(join(home, "prompts/summarize.md"), "utf8")).toBe("Summarize $ARGUMENTS")
  rmSync(join(after, "kit"), { recursive: true })
  expect(local("remove", "./kit").code).toBe(0)
  expect(existsSync(prompt)).toBe(false)
  expect(existsSync(join(home, "skills/review/SKILL.md"))).toBe(true)
})

test("--local keeps hand-written files, edited linked contents and files added inside skills", () => {
  fixture()
  const prompt = join(root, ".pylon/prompts/summarize.md")
  mkdirSync(join(root, ".pylon/prompts"), { recursive: true })
  writeFileSync(prompt, "handwritten")
  const local = (...args: string[]) => cli("package", ...args, "--local")
  expect(local("install", source).code).toBe(1)
  expect(readFileSync(prompt, "utf8")).toBe("handwritten")
  expect(existsSync(join(root, ".pylon/skills/review"))).toBe(false)
  unlinkSync(prompt)
  expect(local("install", source).code).toBe(0)
  writeFileSync(prompt, "edited prompt")
  const skill = join(root, ".pylon/skills/review")
  writeFileSync(join(skill, "notes.md"), "personal notes")
  expect(local("update", source).err).toContain("Locally edited")
  expect(local("remove", source).code).toBe(0)
  expect(lstatSync(skill).isDirectory()).toBe(true)
  expect(lstatSync(prompt).isFile()).toBe(true)
  expect(readFileSync(prompt, "utf8")).toBe("edited prompt")
  expect(readFileSync(join(skill, "notes.md"), "utf8")).toBe("personal notes")
  expect(local("list").out).toContain("No installed")
})

test("--local cannot write through a project skills directory linked to personal skills", () => {
  fixture()
  mkdirSync(join(home, "skills"))
  mkdirSync(join(root, ".pylon"))
  symlinkSync(join(home, "skills"), join(root, ".pylon/skills"))
  expect(cli("package", "install", source, "--local").code).toBe(1)
  expect(existsSync(join(home, "skills/review"))).toBe(false)
})

test("a workspace containing SKILL.md can install itself without copying its package store", () => {
  const ws = join(root, "review")
  mkdirSync(ws)
  writeFileSync(join(ws, "SKILL.md"), "# Local review")
  expect(cliAt(ws, "package", "install", ".", "--local").code).toBe(0)
  expect(readFileSync(join(ws, ".pylon/skills/review/SKILL.md"), "utf8")).toBe("# Local review")
  expect(existsSync(join(ws, ".pylon/skills/review/.pylon"))).toBe(false)
  expect(cliAt(ws, "package", "remove", ".", "--local").code).toBe(0)
  expect(readFileSync(join(ws, "SKILL.md"), "utf8")).toBe("# Local review")
})

test("daemon connects to stdio and authenticated HTTP servers and discovers package changes in an open session", async () => {
  const ws = join(root, "ws")
  mkdirSync(ws)
  fixture()
  expect(cli("mcp", "add", "fixture", "--", process.execPath, join(repo, "tests/fixtures/mock_mcp_server.ts")).code).toBe(0)
  const testToken = "local-test"
  const http = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      if (request.headers.get("authorization") !== `Bearer ${testToken}` || request.headers.get("x-team") !== "dev") {
        return new Response(null, { status: 401 })
      }
      const message = await request.json() as { id?: number; method: string }
      if (message.id === undefined) return new Response(null, { status: 202 })
      const result = message.method === "initialize"
        ? { protocolVersion: "2025-11-25", capabilities: { tools: {} }, serverInfo: { name: "http", version: "1" } }
        : { tools: [] }
      return Response.json({ jsonrpc: "2.0", id: message.id, result })
    },
  })
  expect(cli("mcp", "add", "remote", "--url", http.url.href, "--bearer-token-env-var", "TEST_MCP_TOKEN", "--header", "X-Team: dev").code).toBe(0)
  const socket = join(root, "p.sock")
  const daemon = Bun.spawn([join(repo, "zig/zig-out/bin/pylond"), "--home", home, "--workspace", ws, "--socket", socket,
    "--python-script", join(repo, "python/ptc_worker/runtime.py")], { env: { ...process.env, HOME: root, TEST_MCP_TOKEN: testToken }, stderr: "inherit" })
  const client = new DaemonClient({ homeDir: home, workspace: ws, socketPath: socket, autoSpawn: false })
  async function skills() {
    const result = client.waitForEvent(event => event.type === "skills.state")
    client.skillsList()
    return (await result).payload.skills as SkillSummary[]
  }
  try {
    await client.connect()
    const snapshot = client.waitForEvent(event => event.type === "session.snapshot" && event.session_id === "manage-test")
    // Attachment sends the initial skill list after the session snapshot.
    // A concurrent MCP readiness event need not wait for that list.
    const initialSkills = client.waitForEvent(event => event.type === "skills.state" && event.session_id === "manage-test")
    client.createSession("management", "manage-test")
    const [, initial] = await Promise.all([snapshot, initialSkills])
    expect((initial.payload.skills as SkillSummary[]).map(item => item.name)).not.toContain("summarize")
    const ready = client.waitForEvent(event => {
      if (event.type !== "mcp.state") return false
      const servers = event.payload.servers as McpServerInfo[]
      return servers.length === 2 && servers.every(server => server.source === "user" && server.status === "ready")
    })
    client.mcpList()
    await ready
    expect(cli("package", "install", source).code).toBe(0)
    expect(await skills()).toEqual(expect.arrayContaining([
      expect.objectContaining({ name: "review", kind: "skill", source: "user", valid: true }),
      expect.objectContaining({ name: "summarize", kind: "prompt", visibility: "manual", body: "Summarize $ARGUMENTS" }),
    ]))
    expect(cli("package", "remove", source).code).toBe(0)
    expect((await skills()).map(item => item.name)).not.toContain("summarize")
    writeFileSync(join(source, "skills/review/run.py"), "print('project program')")
    expect(cliAt(ws, "package", "install", source, "--local").code).toBe(0)
    expect(await skills()).toEqual(expect.arrayContaining([
      expect.objectContaining({ name: "review", kind: "skill", source: "project", valid: true, entrypoint: null }),
      expect.objectContaining({ name: "summarize", kind: "prompt", source: "project", visibility: "manual" }),
    ]))
    const denied = client.waitForEvent(e => e.type === "ptc.exec_end", 12_000)
    client.setMode("full_access")
    client.submitPrompt('!skills.run("review")')
    const result = (await denied).payload
    expect(result.ok).toBe(false)
    expect(result.error).toContain("no personal run.py entry point")
  } finally {
    client.close()
    daemon.kill()
    await daemon.exited
    http.stop(true)
  }
}, 20_000)
