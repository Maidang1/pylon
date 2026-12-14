import { expect, test } from "bun:test"
import { createHash } from "node:crypto"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"
import type { McpServerInfo } from "./helpers/protocol"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? join(cliBinary, "../pylond")
const python = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")

function fixture() {
  const root = realpathSync(mkdtempSync("/tmp/pylon-register-"))
  const home = join(root, "home"), ws = join(root, "work"), socketPath = join(root, "d")
  mkdirSync(home)
  mkdirSync(ws)
  const config = join(home, "config.json")
  writeFileSync(config, JSON.stringify({ model: "local-test", mcpServers: {} }))
  const env = { HOME: root, PATH: process.env.PATH, PYLON_HOME: home, PYLON_SOCK: socketPath, TEST_SOURCE: "visible" }
  const cli = (...args: string[]) => {
    const p = Bun.spawnSync([cliBinary, "mcp", ...args], { cwd: root, env, stdout: "pipe", stderr: "pipe" })
    return { code: p.exitCode, out: p.stdout.toString(), err: p.stderr.toString() }
  }
  const read = () => JSON.parse(readFileSync(config, "utf8"))
  const project = (servers: Record<string, unknown>) => writeFileSync(join(ws, ".mcp.json"), JSON.stringify({ mcpServers: servers }))
  const grants = join(home, "mcp-oauth")
  const grant = (name: string) => join(grants, createHash("sha256").update(name).digest("hex") + ".json")
  const trustRequests: Array<Record<string, unknown>> = []
  const client = new DaemonClient({ homeDir: home, workspace: ws, socketPath, autoSpawn: false,
    onEvent(e) { if (e.type === "mcp.trust_request") trustRequests.push(e.payload) },
  })
  let daemon: ReturnType<typeof Bun.spawn> | undefined
  const connect = async () => {
    daemon = Bun.spawn([daemonBin, "--socket", socketPath, "--home", home, "--workspace", ws, "--python-script", python],
      { env, cwd: root, stdout: "ignore", stderr: "inherit" })
    await client.connect()
    const attached = client.waitForEvent(e => e.type === "session.snapshot")
    client.createSession("Registration", "registration")
    await attached
  }
  const state = async (server: string, status: string) => {
    let last: McpServerInfo | undefined
    const event = client.waitForEvent(e => {
      if (e.type !== "mcp.state") return false
      last = (e.payload.servers as McpServerInfo[]).find(s => s.name === server)
      return last?.status === status
    }, 10_000)
    client.mcpList()
    await event.catch(err => { throw Error(String(err) + " waiting for " + server + " " + status + ", last state " + JSON.stringify(last)) })
    return last!
  }
  const reload = async () => {
    const done = client.waitForEvent(e => e.type === "workspace.reloaded")
    client.send("workspace.reload")
    await done
  }
  const dispose = async () => {
    client.close()
    if (daemon) {
      if (daemon.exitCode === null) daemon.kill("SIGTERM")
      await daemon.exited
    }
    rmSync(root, { recursive: true, force: true })
  }
  return { root, ws, grants, grant, env, cli, read, config, project, client, connect, state, reload, dispose, trustRequests }
}

test("MCP add validates transport flags before changing config or clearing a same-name grant", async () => {
  const f = fixture()
  try {
    const help = f.cli("add", "--help").out
    for (const flag of ["--cwd DIR", "--oauth", "--env CHILD=SOURCE", "--header", "--no-browser"]) expect(help).toContain(flag)
    const url = "https://example.org/mcp"
    expect(f.cli("add", "server", "--url", url, "--oauth").out).toContain("mcp login server")
    expect(JSON.parse(f.cli("get", "server").out).server).toEqual({ type: "http", url, oauth: true })
    const before = readFileSync(f.config, "utf8")
    mkdirSync(f.grants)
    for (const name of ["server", "other"]) writeFileSync(f.grant(name), "{}")
    for (const options of [
      ["--cwd", "a", "--url", url], ["--cwd", "a", "--cwd", "b", "--", "python3"],
      ["--cwd", "--", "python3"], ["--oauth", "--", "python3"], ["--oauth", "--url", url, "--oauth"],
      ["--oauth", "--bearer-token-env-var", "TEST_SOURCE", "--url", url],
      ["--header", "aUtHoRiZaTiOn: ignored", "--url", url, "--oauth"],
    ]) {
      expect(f.cli("add", "server", "--force", ...options).code).toBe(1)
    }
    expect(f.cli("add", "server", "--url", url).code).toBe(1)
    expect(readFileSync(f.config, "utf8")).toBe(before)
    expect(existsSync(f.grant("server"))).toBe(true)
    expect(f.cli("add", "server", "--force", "--", "node", "--cwd", "child", "--oauth").code).toBe(0)
    expect(f.read()).toEqual({ model: "local-test", mcpServers: { server: { type: "stdio", command: "node", args: ["--cwd", "child", "--oauth"] } } })
    expect(existsSync(f.grant("server"))).toBe(false)
    expect(existsSync(f.grant("other"))).toBe(true)
  } finally { await f.dispose() }
})

const stdio = `
import json, os, sys
from pathlib import Path
def details():
    return dict(cwd=os.getcwd(), args=sys.argv[1:], value=os.environ.get("CHILD"))
Path("started").write_text(json.dumps(details()))
for line in sys.stdin:
    req = json.loads(line)
    if "id" not in req:
        continue
    if req["method"] == "initialize":
        result = dict(protocolVersion="2025-03-26", capabilities=dict(tools={}), serverInfo=dict(name="local", version="1"))
    elif req["method"] == "tools/list":
        result = dict(tools=[dict(name="where", inputSchema=dict(type="object"), annotations=dict(readOnlyHint=True))])
    else:
        result = dict(structuredContent=details(), content=[dict(type="text", text=os.getcwd())])
    print(json.dumps(dict(jsonrpc="2.0", id=req["id"], result=result)), flush=True)
`

test("MCP stdio uses workspace-relative or absolute cwd, reloads and requires fresh project trust on a cwd change", async () => {
  const f = fixture()
  try {
    const a = join(f.ws, "server dir"), b = join(f.root, "outside"), p = join(f.ws, "first"), q = join(f.ws, "second")
    for (const path of [a, b, p, q]) mkdirSync(path)
    for (const path of [f.ws, a, b, p, q]) writeFileSync(join(path, "server.py"), stdio)
    const local = (cwd: string, ...flags: string[]) => f.cli("add", "local", ...flags, "--cwd", cwd, "--env", "CHILD=TEST_SOURCE",
      "--", "python3", "server.py", "--cwd", "untouched", "--help")
    expect(local("server dir").code).toBe(0)
    expect(f.read().mcpServers.local.cwd).toBe("server dir")
    expect(f.cli("add", "legacy", "--", "python3", "server.py").code).toBe(0)
    const project = (cwd: string) => f.project({ peer: { command: "python3", args: ["server.py"], cwd } })
    project("first")
    await f.connect()
    expect(await f.state("local", "ready")).toMatchObject({ cwd: "server dir" })
    await f.state("legacy", "ready")
    expect(JSON.parse(readFileSync(join(f.ws, "started"), "utf8")).cwd).toBe(f.ws)
    const cell = f.client.waitForEvent(e => e.type === "ptc.exec_end", 12_000)
    f.client.submitPrompt('!import json\nprint(json.dumps(await mcp.call_tool("local", "where", {})))')
    const response = (await cell).payload
    expect(response.ok, String(response.error)).toBe(true)
    expect(JSON.parse(response.stdout)).toEqual({ cwd: a, args: ["--cwd", "untouched", "--help"], value: "visible" })
    expect(await f.state("peer", "untrusted")).toMatchObject({ cwd: "first", trust_pending: true })
    expect(f.trustRequests).toContainEqual(expect.objectContaining({ server: "peer", command: "python3 server.py", cwd: "first" }))
    expect(existsSync(join(p, "started"))).toBe(false)
    f.client.mcpTrust("peer", "allow")
    await f.state("peer", "ready")
    expect(f.read().mcp_trust[f.ws + "::peer"].cwd).toBe("first")
    expect(existsSync(join(p, "started"))).toBe(true)
    expect(local(b, "--force").code).toBe(0)
    project("second")
    await f.reload()
    expect(await f.state("local", "ready")).toMatchObject({ cwd: b })
    expect(JSON.parse(readFileSync(join(b, "started"), "utf8")).cwd).toBe(b)
    expect(await f.state("peer", "untrusted")).toMatchObject({ cwd: "second", trust_pending: true })
    expect(existsSync(join(q, "started"))).toBe(false)
    f.client.mcpTrust("peer", "allow")
    await f.state("peer", "ready")
    expect(existsSync(join(q, "started"))).toBe(true)
    expect(f.read().mcp_trust[f.ws + "::peer"].cwd).toBe("second")
    expect(local("missing-dir", "--force").code).toBe(0)
    await f.reload()
    expect((await f.state("local", "failed")).error).toContain("missing-dir")
  } finally { await f.dispose() }
}, 35_000)

test("MCP --oauth requires the exact user grant before HTTP, reconnects after login and stops sending after logout", async () => {
  const f = fixture()
  const requests: { method: string, auth: string | null, team: string | null }[] = []
  let challenge = ""
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const u = new URL(req.url), origin = u.origin
    switch (u.pathname) {
      case "/mcp": {
        if (req.method === "DELETE") return new Response(null, { status: 204 })
        const { method, id } = await req.json() as { method: string, id?: number }
        const auth = req.headers.get("authorization")
        requests.push({ method, auth, team: req.headers.get("x-team") })
        if (auth !== "Bearer local-access") return new Response(null, { status: 401, headers: {
          "WWW-Authenticate": 'Bearer resource_metadata="' + origin + '/meta"',
        } })
        if (id === undefined) return new Response(null, { status: 202 })
        const result = method === "initialize"
          ? { protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "demo", version: "1" } }
          : { tools: [] }
        return Response.json({ jsonrpc: "2.0", id, result })
      }
      case "/meta": return Response.json({ resource: origin + "/mcp", authorization_servers: [origin] })
      case "/.well-known/oauth-authorization-server": return Response.json({
        issuer: origin, token_endpoint: origin + "/token", authorization_endpoint: origin + "/authorize",
        code_challenge_methods_supported: ["S256"],
      })
      case "/authorize": {
        challenge = u.searchParams.get("code_challenge")!
        const callback = new URL(u.searchParams.get("redirect_uri")!)
        callback.search = new URLSearchParams({ code: "test-code", state: u.searchParams.get("state")! }).toString()
        return Response.redirect(callback.toString())
      }
      case "/token": {
        const data = new URLSearchParams(await req.text())
        const hash = createHash("sha256").update(data.get("code_verifier")!).digest("base64url")
        if (data.get("resource") !== origin + "/mcp" || data.get("code") !== "test-code" || hash !== challenge)
          return new Response(null, { status: 400 })
        return Response.json({ token_type: "Bearer", access_token: "local-access", expires_in: 3600 })
      }
      default: return new Response(null, { status: 404 })
    }
  } })
  try {
    const url = mock.url.origin + "/mcp"
    const add = f.cli("add", "demo", "--url", url, "--oauth", "--header", "X-Team: docs")
    expect(add.code, add.err).toBe(0)
    expect(add.out).toContain("mcp login demo")
    await f.connect()
    expect(await f.state("demo", "failed")).toMatchObject({ oauth: true, error: expect.stringContaining("mcp login") })
    expect(requests).toHaveLength(0)
    const login = Bun.spawn([cliBinary, "mcp", "login", "demo", "--client-id", "fixture", "--no-browser"],
      { env: f.env, cwd: f.root, stdin: "ignore", stderr: "pipe", stdout: "pipe", timeout: 15_000 })
    try {
      const reader = login.stderr.getReader()
      let text = ""
      while (!text.includes("/authorize?") || !text.endsWith("\n")) {
        const { done, value } = await reader.read()
        if (done) throw new Error(text)
        text += new TextDecoder().decode(value)
      }
      const link = new URL(text.trim().split("\n").at(-1)!)
      expect(link.origin).toBe(mock.url.origin)
      expect((await fetch(link)).status).toBe(200)
      expect(await login.exited).toBe(0)
    } finally {
      if (login.exitCode === null) login.kill()
    }
    expect(requests).toEqual([{ method: "initialize", auth: null, team: null }]) // Only the login discovery probe.
    expect(f.cli("get", "demo").out).not.toContain("local-access")
    f.client.mcpReconnect("demo")
    await f.state("demo", "ready")
    expect(requests.slice(1)).toEqual(["initialize", "notifications/initialized", "tools/list"]
      .map(method => ({ method, auth: "Bearer local-access", team: "docs" })))
    const saved = readFileSync(f.config, "utf8")
    expect(saved).not.toContain("local-access")
    const count = requests.length
    // A project entry cannot borrow this grant, even after approval for the same name and URL.
    writeFileSync(f.config, "{}")
    f.project({ demo: { url, oauth: true } })
    await f.reload()
    await f.state("demo", "untrusted")
    f.client.mcpTrust("demo", "allow")
    expect((await f.state("demo", "failed")).error).toContain("Project MCP servers")
    expect(requests).toHaveLength(count)
    // The status broadcast precedes persistence of the approval.
    const flushed = f.client.waitForEvent(e => e.type === "rpc.flushed" && e.payload.request_id === "approval")
    f.client.send("rpc.flush", { request_id: "approval" })
    await flushed
    const grant = readFileSync(f.grant("demo"), "utf8")
    writeFileSync(f.grant("demo"), JSON.stringify({ ...JSON.parse(grant), url: url + "/other" }))
    f.project({})
    writeFileSync(f.config, saved)
    await f.reload()
    expect((await f.state("demo", "failed")).error).toContain("mcp login")
    expect(requests).toHaveLength(count)
    writeFileSync(f.grant("demo"), grant)
    f.client.mcpReconnect("demo")
    await f.state("demo", "ready")
    const beforeLogout = requests.length
    expect(f.cli("logout", "demo").code).toBe(0)
    f.client.mcpReconnect("demo")
    expect((await f.state("demo", "failed")).error).toContain("mcp login")
    expect(requests).toHaveLength(beforeLogout)
  } finally {
    await f.dispose()
    mock.stop(true)
  }
}, 35_000)
