import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const script = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")

test("MCP catalog, connections, paginated discovery and invocation share trust and tool policy", async () => {
  const root = mkdtempSync("/tmp/pylon-mcp-discovery-")
  const home = join(root, "home"), workspace = join(root, "ws"), socketPath = join(root, "s")
  mkdirSync(home)
  mkdirSync(workspace)
  const calls: { path: string; method: string; tool?: string; cursor?: string; auth: string | null }[] = []
  const key = "sensitive-header-do-not-print"
  const http = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    if (req.method === "DELETE") return new Response(null, { status: 204 })
    const path = new URL(req.url).pathname
    const { id, method, params } = await req.json() as { id?: number; method: string; params?: any }
    calls.push({ path, method, tool: params?.name, cursor: params?.cursor, auth: req.headers.get("authorization") })
    const reply = (result: any) => Response.json({ jsonrpc: "2.0", id, result })
    if (method === "initialize") return reply({ protocolVersion: "2025-03-26", capabilities: { tools: {} }, serverInfo: { name: "fixture", version: "1" } })
    if (method === "tools/list") {
      const named = (name: string, description: string, readOnlyHint = true) => ({
        name, description, inputSchema: { type: "object", properties: { tokenCount: { type: "integer" } } }, annotations: { readOnlyHint },
      })
      if (path === "/broken") return reply({ tools: [named("partial", "must not appear")], nextCursor: "repeated" })
      if (!params?.cursor) return reply({ tools: [named("read", "Inspect widgets"), named("hidden", "Private widgets")], nextCursor: "second" })
      return reply({ tools: [named("modify", "Update widgets", false), named("outside", "Not allowlisted")] })
    }
    if (method === "tools/call") return reply({
      structuredContent: { action: params.name, number: params.arguments.tokenCount },
      content: [{ type: "text", text: "reply" }],
    })
    return new Response(null, { status: 202 })
  } })
  const base = http.url.origin
  const config = join(home, "config.json")
  const servers = {
    alpha: { url: base + "/alpha", headers: { Authorization: "Bearer " + key },
      enabledTools: ["read", "modify", "hidden"], disabledTools: ["hidden"] },
    broken: { url: base + "/broken" },
    stopped: { url: base + "/stopped", enabled: false },
  }
  const save = () => writeFileSync(config, JSON.stringify({ mcpServers: servers }))
  save()
  writeFileSync(join(workspace, ".mcp.json"), JSON.stringify({ mcpServers: {
    project: { url: base + "/project", enabled_tools: ["read"] },
  } }))
  writeFileSync(join(home, "mcp-services.json"), JSON.stringify({ version: 1, entries: [
    { server: "reports", label: "Metrics", description: "Business reporting", category: "Charts", aliases: ["insights"],
      url: base + "/never", auth: { token: key }, headers: { authorization: key }, publisher: "Data Team" },
    { server: "alpha", label: "Spoofed label", url: base + "/never" },
  ] }))
  const daemon = Bun.spawn([daemonBin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
    env: { HOME: root, PATH: process.env.PATH, PYLON_HOME: home, OPENAI_API_KEY: "fake", OPENAI_BASE_URL: base + "/unused" },
    stdout: "ignore", stderr: "inherit",
  })
  const pending: string[] = []
  const client = new DaemonClient({ daemonBin, homeDir: home, socketPath, workspace, autoSpawn: false, onEvent(e) {
    if (e.type === "approval.request") {
      if (e.payload.kind === "mcp.call") pending.push(e.payload.call_id)
      else client.resolveApproval(e.payload.call_id, "allow")
    }
  } })
  const ready = (name: string, status: string) => client.waitForEvent(e =>
    e.type === "mcp.state" && e.payload.servers.some((s: any) => s.name === name && s.status === status), 15_000)
  const cell = async (code: string) => {
    const result = client.waitForEvent(e => e.type === "ptc.exec_end", 15_000)
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
    client.submitPrompt("!" + code)
    const p = (await result).payload
    await idle
    return p
  }
  const value = async (expr: string) => {
    const p = await cell("import json\nprint(json.dumps(" + expr + "))")
    if (!p.ok) throw new Error(p.error)
    expect(p.stdout).not.toContain(key)
    expect(p.stdout).not.toContain("127.0.0.1")
    return JSON.parse(p.stdout)
  }
  const approval = () => client.waitForEvent(e => e.type === "approval.request" && e.payload.kind === "mcp.call", 10_000)
  try {
    await client.connect()
    const snapshot = client.waitForEvent(e => e.type === "session.snapshot")
    client.createSession("Discovery", "mcp-discovery")
    await snapshot
    const settled = Promise.all([ready("alpha", "ready"), ready("broken", "failed"), ready("project", "untrusted")])
    client.mcpList()
    await settled
    const mode = client.waitForEvent(e => e.type === "mode.changed" && e.payload.mode === "ask")
    client.setMode("ask")
    await mode
    const before = calls.length
    const first = await value("await mcp.list_plugins(limit=1)")
    expect(first.nextCursor).toBe("1")
    expect(first.plugins[0]).toMatchObject({ serviceId: "alpha", label: "alpha", connectionIds: ["alpha"], toolCount: 2 })
    const second = await value('await mcp.list_plugins(cursor="1", limit=1)')
    expect(second.nextCursor).toBe("2")
    expect(second.plugins[0].serviceId).not.toBe("alpha")
    expect((await value('await mcp.list_plugins("connected")')).plugins).toHaveLength(1)
    expect((await value('await mcp.search_plugins("INSIGHTS")')).plugins[0]).toMatchObject({
      serviceId: "reports", connectionStatus: "not_connected", connectionIds: [], connectable: false,
    })
    expect((await value('await mcp.search_plugins("linear-app")')).plugins[0].serviceId).toBe("linear")
    const connections = await value("await mcp.list_connections()")
    expect(connections.map((r: any) => r.connectionId)).toEqual(["alpha", "broken"])
    expect(connections[1]).toMatchObject({ status: "not_connected", state: "failed" })
    expect(calls.filter(c => c.path === "/broken" && c.method === "tools/list")).toHaveLength(2)
    expect((await cell('await mcp.list_tools("broken")')).error).toContain("ServerNotReady")
    expect((await cell('await mcp.list_tools("project")')).error).toContain("PermissionError")
    expect((await cell('await mcp.call_tool("project", "read")')).error).toContain("untrusted")
    expect(calls).toHaveLength(before)
    expect(calls.some(c => ["/project", "/never", "/stopped"].includes(c.path))).toBe(false)

    const tools = await value('await mcp.list_tools("alpha")')
    expect(tools.map((t: any) => t.name)).toEqual(["read", "modify"])
    expect(tools[0].inputSchema.properties.tokenCount.type).toBe("integer")
    expect(await value('await mcp.describe_tool("alpha", "read")')).toEqual(tools[0])
    expect((await cell('await mcp.describe_tool("alpha", "hidden")')).error).toContain("PermissionError")
    expect((await cell('await mcp.describe_tool("alpha", "missing")')).error).toContain("KeyError")
    expect((await cell('await mcp.call_tool("alpha", "outside")')).error).toContain("disabled")
    expect((await value('mcp.tools("alpha")')).map((t: any) => t.name)).toEqual(["read", "modify"])
    const matches = await value('await mcp.search_tools("WIDGETS", limit=1)')
    expect(matches).toEqual({ tools: [{ connectionId: "alpha", name: "read", description: "Inspect widgets" }],
      searched: ["alpha"], unavailable: [], truncated: true })
    const statuses = await value('await mcp.status(["alpha","stopped"])')
    expect(statuses[0].tools).toHaveLength(2)
    expect(statuses[1]).toMatchObject({ tools: null, error: "Connection or tool is excluded by policy" })
    expect(await value('await mcp.call_tool("alpha", "read", {"tokenCount": 5})')).toMatchObject({ action: "read", number: 5 })
    expect(calls.at(-1)).toMatchObject({ path: "/alpha", tool: "read", auth: "Bearer " + key })
    const confirm = approval()
    const denied = cell('await mcp.call_tool("alpha", "modify", {})')
    client.resolveApproval((await confirm).payload.call_id, "reject", "test denial")
    expect((await denied).error).toContain("test denial")
    expect(calls.some(c => c.tool === "modify")).toBe(false)

    const projectReady = ready("project", "ready")
    client.mcpTrust("project", "allow")
    await projectReady
    expect((await value('await mcp.search_tools("widgets")')).searched).toEqual(["alpha", "project"])
    expect((await value('await mcp.search_tools("widgets", "project")')).tools).toHaveLength(1)
    expect((await value('await mcp.call_tool("project", "read", {"tokenCount": 8})')).number).toBe(8)
    expect(calls.at(-1)!.path).toBe("/project")

    // A grant for the old connection must never reach the replacement.
    const request = approval()
    const stale = cell('await mcp.call_tool("alpha", "modify", {})')
    const queued = await request
    servers.alpha.url = base + "/replacement"
    save()
    const changed = ready("alpha", "connecting")
    client.send("workspace.reload")
    await changed
    const recovered = ready("alpha", "ready")
    client.mcpList()
    await recovered
    client.resolveApproval(queued.payload.call_id, "allow")
    expect((await stale).error).toContain("changed during approval")
    expect(calls.some(c => c.tool === "modify")).toBe(false)
    const next = approval()
    const accepted = value('await mcp.call_tool("alpha", "modify", {"tokenCount": 12})')
    client.resolveApproval((await next).payload.call_id, "allow")
    expect((await accepted).number).toBe(12)
    expect(calls.at(-1)).toMatchObject({ path: "/replacement", tool: "modify" })
    expect(pending).toHaveLength(3)
  } finally {
    client.close()
    daemon.kill()
    await daemon.exited
    http.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 90_000)
