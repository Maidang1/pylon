import { expect, test } from "bun:test"
import { createHash } from "node:crypto"
import { mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, statSync, unlinkSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

test("overlapping OAuth 401s replay each POST once and observe replacement and logout", async () => {
  const root = mkdtempSync("/tmp/pylon-retry-")
  const ws = join(root, "ws"), socket = join(root, "d")
  mkdirSync(ws)
  mkdirSync(join(root, "mcp-oauth"))
  const creds = join(root, "mcp-oauth", createHash("sha256").update("oauth").digest("hex") + ".json")
  const arrivals = Promise.withResolvers<void>(), replay = Promise.withResolvers<void>()
  const requests = new Map<string, Array<{ payload: string; sid: string | null; auth: string | null }>>()
  const deletes: Array<string | null> = []
  let refreshes = 0
  const replace = (access: string) => {
    writeFileSync(creds + ".new", JSON.stringify({
      url: mock.url.origin, client: "fixture", resource: mock.url.origin, endpoint: mock.url.origin + "/token",
      access, refresh: "original", expires: null,
    }), { mode: 0o600 })
    renameSync(creds + ".new", creds)
  }
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req): Promise<Response> {
    if (new URL(req.url).pathname === "/token") {
      refreshes++
      // Include token rotation while reissuing identical access bytes. A late
      // 401 for the old revision must never rotate this grant a second time.
      return Response.json({ token_type: "Bearer", access_token: "shared", refresh_token: "rotated", expires_in: 3600 })
    }
    if (req.method === "DELETE") {
      deletes.push(req.headers.get("authorization"))
      return new Response(null, { status: 401 })
    }
    const payload = await req.text()
    const call = JSON.parse(payload)
    const ok = (result: unknown) => Response.json({ jsonrpc: "2.0", id: call.id, result }, { headers: { "mcp-session-id": "session" } })
    const denied = () => new Response("revoked", { status: 401, headers: { "mcp-session-id": "rejected-session" } })
    if (call.method === "initialize") return ok({ protocolVersion: "2025-03-26", capabilities: { tools: {} } })
    if (call.method === "tools/list") return ok({ tools: [{ name: "ping", inputSchema: { type: "object" }, annotations: { readOnlyHint: true } }] })
    if (call.method !== "tools/call") return new Response(null, { status: 202 })

    const key: string = call.params.arguments.key
    const attempts = requests.get(key) ?? []
    attempts.push({ payload, sid: req.headers.get("mcp-session-id"), auth: req.headers.get("authorization") })
    requests.set(key, attempts)
    switch (key) {
      case "one": case "two": case "late": {
        if (attempts.length === 1) {
          if (requests.size === 3) arrivals.resolve()
          await arrivals.promise
          if (key === "late") await replay.promise
          return denied()
        }
        replay.resolve()
        break
      }
      case "denied": case "static": return denied()
      case "forbidden": return new Response(null, { status: 403 })
      case "replace":
        if (attempts.length === 1) { replace("new-login"); return denied() }
        break
      case "logout":
        unlinkSync(creds)
        return denied()
    }
    return ok({ content: [{ type: "text", text: key }] })
  } })
  replace("shared")
  writeFileSync(join(root, "config.json"), JSON.stringify({ mcpServers: { oauth: {
    url: mock.url.origin, headers: { Authorization: "Bearer static" }, timeout_ms: 5000,
  } } }))
  const daemon = Bun.spawn([join(cliBinary, "../pylond"), "--home", root, "--workspace", ws, "--socket", socket], {
    env: { ...process.env, HOME: root }, stdout: "ignore", stderr: "ignore",
  })
  const errors: unknown[] = []
  const client = new DaemonClient({ socketPath: socket, workspace: ws, homeDir: root, autoSpawn: false, onEvent(e) {
    if (e.type === "mcp.call_end") errors.push(e.payload.ok === true ? null : e.payload.error)
  } })
  async function call(...keys: string[]) {
    errors.length = 0
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 8000)
    const coroutines = keys.map(k => `mcp.call("oauth", "ping", {"key": "${k}"})`)
    client.submitPrompt(`!await __import__("asyncio").gather(${coroutines.join(",")}, return_exceptions=True)`)
    await idle
    expect(errors.length).toBe(keys.length)
  }

  try {
    await client.connect()
    const snapshot = client.waitForEvent(e => e.type === "session.snapshot")
    client.createSession("OAuth retry", "retry")
    await snapshot
    const ready = client.waitForEvent(e => e.type === "mcp.state" && (e.payload.servers as Array<{ status: string }>).some(s => s.status === "ready"))
    client.mcpList()
    await ready
    await call("one", "two", "late")
    expect(errors).toEqual([null, null, null])
    expect(refreshes).toBe(1)
    for (const attempts of requests.values()) {
      expect(attempts).toHaveLength(2)
      expect(attempts[0]).toEqual(attempts[1]!)
      expect(attempts[1]!.sid).toBe("session")
      expect(attempts[1]!.auth).toBe("Bearer shared")
    }
    expect(JSON.parse(readFileSync(creds, "utf8")).refresh).toBe("rotated")

    await call("denied")
    expect(String(errors[0])).toContain("401")
    expect(requests.get("denied")).toHaveLength(2)
    expect(refreshes).toBe(2)

    await call("forbidden")
    expect(String(errors[0])).toContain("403")
    expect(requests.get("forbidden")).toHaveLength(1)

    await call("replace")
    expect(errors).toEqual([null])
    expect(requests.get("replace")!.map(r => r.auth)).toEqual(["Bearer shared", "Bearer new-login"])

    await call("logout")
    expect(String(errors[0])).toContain("401")
    expect(requests.get("logout")).toHaveLength(1)
    await call("static")
    expect(String(errors[0])).toContain("401")
    expect(requests.get("static")!.map(r => r.auth)).toEqual(["Bearer static"])

    replace("close-login")
    client.close()
    daemon.kill("SIGTERM")
    await daemon.exited
    expect(deletes).toEqual(["Bearer close-login"])
    expect(refreshes).toBe(2)
  } finally {
    arrivals.resolve()
    replay.resolve()
    client.close()
    if (daemon.exitCode === null) daemon.kill("SIGKILL")
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 25_000)

test("refresh helpers compare the rejected file revision under the cross-process grant lock", async () => {
  const root = mkdtempSync("/tmp/pylon-flock-"), creds = join(root, "grant.json")
  const release = Promise.withResolvers<void>(), entered = Promise.withResolvers<void>()
  let exchanges = 0
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch() {
    exchanges++
    entered.resolve()
    await release.promise
    return Response.json({ token_type: "Bearer", access_token: "second", refresh_token: "rotated" })
  } })
  const url = mock.url.origin
  const helper = join(import.meta.dir, "../zig/core/oauth.py")
  const run = (...args: string[]) => Bun.spawn(["python3", "-I", helper, args[0]!, creds, url, ...args.slice(1)], { stdout: "pipe", stderr: "inherit" })
  try {
    writeFileSync(creds, JSON.stringify({ url, client: "client", resource: url, endpoint: url, access: "first", refresh: "r", expires: null }))
    const stat = statSync(creds, { bigint: true })
    const revision = `{"inode":${stat.ino},"mtime_ns":${stat.mtimeNs},"ctime_ns":${stat.ctimeNs}}`
    const first = run("refresh", "--revision", revision)
    await entered.promise
    const second = run("refresh", "--revision", revision)
    release.resolve()
    expect(await first.exited).toBe(0)
    expect(await second.exited).toBe(0)
    expect(await new Response(second.stdout).text()).toBe("")
    expect(JSON.parse(readFileSync(creds, "utf8")).refresh).toBe("rotated")

    expect(await run("logout").exited).toBe(0)
    expect(await run("refresh", "--revision", revision).exited).toBe(0)
    expect(await Bun.file(creds).exists()).toBe(false)
    expect(exchanges).toBe(1)
  } finally {
    release.resolve()
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
})

test("refresh rotation survives Esc and caller timeout, and shutdown drains a hung refresh", async () => {
  const root = mkdtempSync("/tmp/pylon-rotation-")
  const ws = join(root, "ws"), socket = join(root, "d")
  mkdirSync(ws)
  mkdirSync(join(root, "mcp-oauth"))
  const creds = join(root, "mcp-oauth", createHash("sha256").update("oauth").digest("hex") + ".json")
  const exchanges: string[] = []
  let generation = 0, acceptedAccess = ""
  let entered = Promise.withResolvers<void>(), response = Promise.withResolvers<void>()
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req): Promise<Response> {
    if (new URL(req.url).pathname === "/token") {
      const token = new URLSearchParams(await req.text()).get("refresh_token") ?? ""
      exchanges.push(token)
      if (token !== "refresh-" + generation) return Response.json({ error: "invalid_grant" }, { status: 400 })
      // The old refresh credential is now spent. Delay delivery of the
      // replacement until after the calling MCP operation has returned.
      const next = ++generation
      entered.resolve()
      await response.promise
      return Response.json({ token_type: "Bearer", access_token: "access-" + next, refresh_token: "refresh-" + next, expires_in: 3600 })
    }
    if (req.method === "DELETE") return new Response(null, { status: 204 })
    const call = await req.json() as { method: string; id?: number }
    if (call.id === undefined) return new Response(null, { status: 202 })
    const ok = (result: unknown) => Response.json({ jsonrpc: "2.0", id: call.id, result }, { headers: { "mcp-session-id": "rotation" } })
    if (call.method === "initialize") return ok({ protocolVersion: "2025-03-26", capabilities: { tools: {} } })
    if (call.method === "tools/list") return ok({ tools: [{ name: "ping", inputSchema: { type: "object" }, annotations: { readOnlyHint: true } }] })
    if (req.headers.get("authorization") !== acceptedAccess) return new Response(null, { status: 401 })
    return ok({ content: [{ type: "text", text: "pong" }] })
  } })
  const url = server.url.origin
  writeFileSync(creds, JSON.stringify({ url, client: "client", resource: url, endpoint: url + "/token", access: "access-0", refresh: "refresh-0", expires: null }), { mode: 0o600 })
  writeFileSync(join(root, "config.json"), JSON.stringify({ mcpServers: { oauth: { url, timeout_ms: 1500 } } }))
  const daemon = Bun.spawn([join(cliBinary, "../pylond"), "--home", root, "--workspace", ws, "--socket", socket], {
    env: { ...process.env, HOME: root }, stdout: "ignore", stderr: "ignore",
  })
  const client = new DaemonClient({ socketPath: socket, homeDir: root, workspace: ws, autoSpawn: false })
  try {
    await client.connect()
    const ready = client.waitForEvent(e => e.type === "mcp.state" && (e.payload.servers as Array<{ status: string }>).some(s => s.status === "ready"))
    client.createSession("OAuth rotation", "rotation")
    client.mcpList()
    await ready

    for (const interrupt of [true, false]) {
      entered = Promise.withResolvers<void>()
      response = Promise.withResolvers<void>()
      const end = client.waitForEvent(e => e.type === "mcp.call_end", 4000)
      const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 4000)
      client.submitPrompt("!await mcp.oauth.ping()")
      await entered.promise
      if (interrupt) client.send("stream.interrupt", {})
      const event = await end
      expect(String(event.payload.error)).toContain(interrupt ? "Interrupted by user during MCP OAuth refresh" : "MCP OAuth refresh timed out")
      await idle
      response.resolve()
      const rotated = "refresh-" + generation
      const saved = () => JSON.parse(readFileSync(creds, "utf8")).refresh
      for (let i = 0; i < 200 && saved() !== rotated; i++) await Bun.sleep(10)
      expect(saved()).toBe(rotated)
    }

    acceptedAccess = "Bearer access-3"
    const success = client.waitForEvent(e => e.type === "mcp.call_end")
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
    client.submitPrompt("!await mcp.oauth.ping()")
    expect((await success).payload.ok).toBe(true)
    await idle
    expect(exchanges).toEqual(["refresh-0", "refresh-1", "refresh-2"])

    entered = Promise.withResolvers<void>()
    response = Promise.withResolvers<void>()
    acceptedAccess = ""
    client.submitPrompt("!await mcp.oauth.ping()")
    await entered.promise
    const started = performance.now()
    daemon.kill("SIGTERM")
    expect(await daemon.exited).toBe(0)
    expect(performance.now() - started).toBeLessThan(4500)
  } finally {
    response.resolve()
    client.close()
    if (daemon.exitCode === null) daemon.kill("SIGKILL")
    await daemon.exited
    server.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 20_000)
