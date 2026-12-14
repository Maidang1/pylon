import { expect, test } from "bun:test"
import { createHash } from "node:crypto"
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

test("MCP browser consent uses PKCE and the daemon refreshes the token for the configured resource", async () => {
  const root = mkdtempSync("/tmp/pylon-oauth-"), home = join(root, "home"), ws = join(root, "ws"), socket = join(root, "d")
  mkdirSync(home); mkdirSync(ws)
  const env = { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: socket }
  let challenge = "", verifier = "", audience = "", observed = "", refreshes = 0
  let holdRefresh = false, holdDelete = false
  const releaseRefresh = Promise.withResolvers<void>()
  let receivedToolCall = false, cancelGrant = "", cancelAttempts = 0
  const deletes: Array<[string | null, string | null]> = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const url = new URL(req.url), origin = url.origin
    switch (url.pathname) {
      case "/meta": return Response.json({ resource: origin + "/mcp", authorization_servers: [origin] })
      case "/.well-known/oauth-authorization-server": return Response.json({
        issuer: origin, token_endpoint: origin + "/token", registration_endpoint: origin + "/register",
        authorization_endpoint: origin + "/authorize", code_challenge_methods_supported: ["S256"],
        authorization_response_iss_parameter_supported: true,
      })
      case "/register": return Response.json({ client_id: "fixture-client" })
      case "/authorize": {
        challenge = url.searchParams.get("code_challenge")!
        const callback = new URL(url.searchParams.get("redirect_uri")!)
        callback.search = new URLSearchParams({ code: "sample-code", iss: origin, state: url.searchParams.get("state")! }).toString()
        return Response.redirect(callback.toString())
      }
      case "/token": {
        const params = new URLSearchParams(await req.text())
        if (params.get("grant_type") === "refresh_token") {
          if (params.get("refresh_token") !== "fixture-refresh") return new Response(null, { status: 400 })
          refreshes++
          if (refreshes === 1) await releaseRefresh.promise
          if (holdRefresh) return new Promise<Response>(() => {})
          return Response.json({ token_type: "Bearer", access_token: "fixture-access", expires_in: 3600 })
        }
        verifier = params.get("code_verifier")!
        audience = params.get("resource")!
        return Response.json({ token_type: "Bearer", access_token: "expired", refresh_token: "fixture-refresh", expires_in: 0 })
      }
      case "/mcp": {
        if (req.method === "DELETE") {
          deletes.push([req.headers.get("mcp-session-id"), req.headers.get("authorization")])
          if (holdDelete) return new Promise<Response>(() => {})
          return new Response(null, { status: 204 })
        }
        observed = req.headers.get("authorization") ?? ""
        const call = await req.json() as { method: string; id?: number }
        if (call.method === "notifications/cancelled") cancelAttempts++
        if (observed === "Bearer revoked") await Bun.sleep(850)
        if (observed !== "Bearer fixture-access") return new Response("", { status: 401, headers: { "WWW-Authenticate": 'Bearer resource_metadata="' + origin + '/meta"' } })
        if (call.method === "tools/call") {
          receivedToolCall = true
          return new Promise<Response>(() => {})
        }
        if (call.method === "notifications/cancelled") cancelGrant = observed
        if (call.id === undefined) return new Response(null, { status: 202 })
        const result = call.method === "initialize" ? { protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "local", version: "1" } } : { tools: [{ name: "ping", inputSchema: { type: "object" }, annotations: { readOnlyHint: true } }] }
        return Response.json({ jsonrpc: "2.0", id: call.id, result }, { headers: { "mcp-session-id": "fixture-session" } })
      }
      default: return new Response(null, { status: 404 })
    }
  } })
  const spawn = (...args: string[]) => Bun.spawn([cliBinary, ...args], { env, cwd: ws, stderr: "pipe", stdout: "pipe" })
  const daemon = Bun.spawn([process.env.PYLON_DAEMON_BIN ?? join(cliBinary, "../pylond"), "--home", home, "--workspace", ws, "--socket", socket], { env, stderr: "ignore", stdout: "ignore" })
  let lastState: unknown
  const client = new DaemonClient({ onEvent(e) { if (e.type === "mcp.state") lastState = e.payload.servers }, socketPath: socket, homeDir: home, workspace: ws, autoSpawn: false })
  try {
    expect(await spawn("mcp", "add", "oauth", "--url", mock.url.origin + "/mcp").exited).toBe(0)
    const login = spawn("mcp", "login", "oauth", "--no-browser"), reader = login.stderr.getReader()
    let log = ""
    while (!log.includes("/authorize?") || !log.endsWith("\n")) {
      const { done, value } = await reader.read()
      if (done) throw Error(log)
      log += new TextDecoder().decode(value)
    }
    const link = log.trim().split("\n").at(-1)!
    expect((await fetch(link)).status).toBe(200)
    expect(await login.exited).toBe(0)
    expect(challenge).toBe(createHash("sha256").update(verifier).digest("base64url"))
    expect(audience).toBe(mock.url.origin + "/mcp")
    const creds = join(home, "mcp-oauth", readdirSync(join(home, "mcp-oauth"))[0]!)
    expect(statSync(creds).mode & 0o777).toBe(0o600)
    expect(readFileSync(join(home, "config.json"), "utf8")).not.toContain("fixture-refresh")
    const configFile = join(home, "config.json")
    const config = JSON.parse(readFileSync(configFile, "utf8"))
    config.mcpServers.oauth.timeout_ms = 1500
    writeFileSync(configFile, JSON.stringify(config))
    await client.connect()
    const ready = client.waitForEvent(e => e.type === "mcp.state" && (e.payload.servers as Array<{ status: string }>).some(s => s.status === "ready"), 8000)
    client.send("session.create", { session_id: "oauth-test" })
    client.send("workspace.reload", {})
    client.send("mcp.reconnect", { server: "oauth" })
    // Reconnect while the provider has consumed the grant but hasn't
    // returned its replacement yet. Wait for the daemon to process both.
    for (let i = 0; i < 200 && !refreshes; i++) await Bun.sleep(20)
    expect(refreshes).toBe(1)
    const ack = client.waitForEvent(e => e.type === "mcp.state" && e.seq === 0, 4000)
    client.send("mcp.reconnect", { server: "oauth" })
    client.send("mcp.list", {})
    await ack
    releaseRefresh.resolve()
    await ready.catch(err => { throw Error(String(err) + " " + JSON.stringify(lastState) + " refreshes=" + refreshes) })
    expect(observed).toBe("Bearer fixture-access")
    expect(refreshes).toBe(1)
    const valid = readFileSync(creds, "utf8")
    holdRefresh = true
    for (const cancel of [true, false]) {
      // Exercise a proactive refresh and a forced refresh after a rejected POST.
      writeFileSync(creds, JSON.stringify(cancel ? { ...JSON.parse(valid), expires: 0 } : { ...JSON.parse(valid), access: "revoked" }))
      const before = refreshes
      const end = client.waitForEvent(e => e.type === "mcp.call_end", 8000)
      const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 8000)
      client.submitPrompt("!await mcp.oauth.ping()")
      for (let i = 0; i < 200 && before === refreshes; i++) await Bun.sleep(20)
      expect(refreshes).toBe(before + 1)
      if (cancel) client.send("stream.interrupt", {})
      const result = await end
      await idle
      expect(String(result.payload.error)).toContain(cancel ? "Interrupted by user during MCP OAuth refresh" : "MCP OAuth refresh timed out")
      expect(refreshes).toBe(before + 1)
      expect(cancelAttempts).toBe(0)
      if (!cancel) expect(Number(result.payload.duration_ms)).toBeLessThan(2100)
    }
    holdRefresh = false
    // After replay has actually been sent, interrupt must notify the same session.
    writeFileSync(creds, JSON.stringify({ ...JSON.parse(valid), access: "retry-before-interrupt" }))
    const beforeReplay = refreshes
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 8000)
    client.submitPrompt("!await mcp.oauth.ping()")
    for (let i = 0; i < 150 && !receivedToolCall; i++) await Bun.sleep(10)
    expect(receivedToolCall).toBe(true)
    expect(refreshes).toBe(beforeReplay + 1)
    writeFileSync(creds, JSON.stringify({ ...JSON.parse(valid), expires: Date.now() / 1000 + 15 }))
    const beforeCancel = refreshes
    client.send("stream.interrupt", {})
    await idle
    expect(cancelAttempts).toBe(1)
    expect(cancelGrant).toBe("Bearer fixture-access")
    expect(refreshes).toBe(beforeCancel)
    holdDelete = true
    client.close()
    const started = performance.now()
    daemon.kill("SIGTERM")
    await daemon.exited
    expect(performance.now() - started).toBeLessThan(4500)
    expect(deletes).toContainEqual(["fixture-session", "Bearer fixture-access"])
    expect(await spawn("mcp", "logout", "oauth").exited).toBe(0)
    expect(readdirSync(join(home, "mcp-oauth"))).toEqual([])
  } finally {
    releaseRefresh.resolve()
    client.close(); if (daemon.exitCode === null) daemon.kill("SIGKILL"); await daemon.exited; mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 20_000)
