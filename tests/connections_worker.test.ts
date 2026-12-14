import { expect, test } from "bun:test"
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]
const fake = "fixture-only-mcp-secret"

function endpoint() {
  const requests: { method: string; auth: string | null; path: string }[] = []
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const path = new URL(req.url).pathname
      const auth = req.headers.get("authorization")
      const call = req.method === "DELETE" ? { method: "DELETE" } : await req.json() as Frame
      requests.push({ method: call.method, auth, path })
      if (call.method === "DELETE") return new Response(null, { status: 204 })
      // Deliberately echo the rejected header to catch accidental logging.
      if (auth !== "Bearer " + fake) return new Response(String(auth), { status: 401 })
      if (call.method === "notifications/initialized") return new Response(null, { status: 202 })
      const result = call.method === "initialize"
        ? { protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "fixture", version: "1" } }
        : call.method === "tools/list"
          ? { tools: [{ name: "ping", description: "Fixture ping", inputSchema: { type: "object" }, annotations: { readOnlyHint: true } }] }
          : { content: [{ type: "text", text: "pong" }] }
      return Response.json({ jsonrpc: "2.0", id: call.id, result }, { headers: { "mcp-session-id": "fixture-session" } })
    },
  })
  return { requests, url: server.url.origin + "/mcp", stop: () => server.stop(true) }
}

function configure(home: string, settings: Frame) {
  const path = join(home, "config.json")
  writeFileSync(path, JSON.stringify({ ...JSON.parse(readFileSync(path, "utf8")), ...settings }))
  return path
}

test("Prime static MCP token pins the endpoint, verifies, rotates and removes the grant", async () => {
  await isolated(async ({ home, ws, connect }) => {
    const http = endpoint()
    try {
      const config = configure(home, { mcpServers: {
        fixture: { url: http.url }, disabled: { enabled: false, url: http.url },
        fixed: { url: http.url, headers: { Authorization: "configured" } },
      } })
      writeFileSync(join(ws, ".mcp.json"), JSON.stringify({ mcpServers: { project: { url: http.url } } }))
      const original = readFileSync(config, "utf8")
      const c = connect(daemon)
      const folder = join(home, "mcp-oauth")
      for (const server of ["disabled", "project", "missing", "fixed"]) {
        const denied = await c.request("set_mcp_static_token", { server, token: fake }, false)
        expect(JSON.stringify(denied)).not.toContain(fake)
      }
      for (const token of [" ", fake + "\r\nextra", 12]) {
        await c.request("set_mcp_static_token", { server: "fixture", token }, false)
      }
      expect(existsSync(folder)).toBe(false)
      const bad = await c.request("set_mcp_static_token", { server: "fixture", token: fake + "-wrong" })
      expect(bad.data).toEqual({ server: "fixture", endpoint: http.url, verified: false, toolCount: null, error: "http-unauthorized" })
      const installed = await c.request("set_mcp_static_token", { server: "fixture", token: "  " + fake + " " })
      expect(installed.data).toEqual({ server: "fixture", endpoint: http.url, verified: true, toolCount: 1, error: null })
      const file = join(folder, readdirSync(folder)[0]!)
      expect(statSync(file).mode & 0o777).toBe(0o600)
      expect(JSON.parse(readFileSync(file, "utf8"))).toMatchObject({ url: http.url, access: fake, verified: true, toolCount: 1 })
      expect(http.requests.filter(x => x.auth === "Bearer " + fake).map(x => x.method)).toContain("tools/list")
      const roster = await c.request("get_mcp_connections")
      expect(roster.data.connections).toContainEqual(expect.objectContaining({ server: "fixture", connected: true }))
      expect(JSON.stringify([bad, installed, roster, await c.request("get_system_prompt")])).not.toContain(fake)
      for (const removed of [true, false]) {
        expect((await c.request("remove_mcp_connection", { server: "fixture" })).data).toEqual({ server: "fixture", removed })
      }
      expect(readdirSync(folder)).toEqual([])
      expect(readFileSync(config, "utf8")).toBe(original)
      await c.end()
      expect(await c.err).not.toContain(fake)
    } finally { http.stop() }
  })
}, 30_000)

test("Prime ACP MCP sets are live, session-local and owner-fenced", async () => {
  await isolated(async ({ connect, home, ws, release }) => {
    const http = endpoint()
    try {
      const c = connect(daemon)
      const other = connect(daemon)
      const first = (await c.request("get_state")).data.sessionId
      await other.request("new_session")
      expect((await other.request("get_state")).data.sessionId).not.toBe(first)
      const replace = "replace_acp_mcp_servers"
      const spec = { type: "http", name: "ephemeral", url: http.url, headers: { Authorization: "Bearer " + fake } }
      const owned = { ownerId: "client-a", servers: [spec] }
      const config = readFileSync(join(home, "config.json"), "utf8")
      await c.request(replace, { servers: [] }, false)
      await c.request(replace, { ownerId: "client-a", servers: [{ type: "stdio", name: "untrusted", cwd: ws, command: "/usr/bin/false" }] }, false)
      expect((await c.request(replace, owned)).frame).not.toHaveProperty("data")
      let roster: Frame = {}
      for (let n = 0; n < 60; n++) {
        roster = (await c.request("get_mcp_connections")).data
        if (roster.connections[0]?.connected) break
        await Bun.sleep(25)
      }
      expect(roster.connections[0]).toMatchObject({ server: "ephemeral", connected: true })
      expect((await other.request("get_mcp_connections")).data.connections).toEqual([])
      await c.request(replace, owned)
      await c.request(replace, { ...owned, ownerId: "client-b" }, false)
      await c.request(replace, { ...owned, servers: [spec, spec] }, false)
      await c.request(replace, { ownerId: "client-b", servers: [] })
      expect(http.requests.filter(x => x.method === "initialize")).toHaveLength(1)
      const prompt = (await c.request("get_system_prompt")).data.systemPrompt
      expect(prompt).toContain("ephemeral")
      expect(JSON.stringify([roster, prompt])).not.toContain(fake)
      await c.request("prompt", { message: "wait" })
      await c.request(replace, owned, false)
      await c.request(replace, { ownerId: "client-a", servers: [] })
      release()
      await c.until("agent_end")
      expect((await c.request("get_mcp_connections")).data.connections).toEqual([])
      expect(http.requests.some(x => x.method === "DELETE")).toBe(true)
      expect(readFileSync(join(home, "config.json"), "utf8")).toBe(config)
      expect(existsSync(join(home, "mcp-oauth"))).toBe(false)
    } finally { release(); http.stop() }
  })
}, 30_000)
