import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

interface Rpc {
  id?: number
  method: string
  params?: { arguments?: { key: string } }
}

function reply(call: Rpc, result: unknown, session?: string) {
  return Response.json({ jsonrpc: "2.0", id: call.id, result }, {
    headers: session ? { "Mcp-Session-Id": session } : {},
  })
}

type Fixture = {
  client: DaemonClient
  peer: () => Promise<DaemonClient>
  removeServer: () => void
  daemon: Bun.Subprocess
}

async function withServer(
  handle: (req: Request, call: Rpc, session: number) => Response | Promise<Response> | undefined,
  run: (fixture: Fixture) => Promise<void>,
) {
  let generation = 0
  const http = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const call: Rpc = req.method === "DELETE" ? { method: "DELETE" } : await req.json() as Rpc
    if (call.method === "initialize") generation++
    const handled = handle(req, call, generation)
    if (handled !== undefined) return handled
    switch (call.method) {
      case "initialize":
        return reply(call, { protocolVersion: "2025-03-26", capabilities: { tools: {} } }, "session-" + generation)
      case "tools/list":
        return reply(call, { tools: [{ name: "ping", inputSchema: { type: "object" }, annotations: { readOnlyHint: true } }] })
      case "tools/call":
        return reply(call, { content: [{ type: "text", text: "pong" }] })
      default:
        return new Response(null, { status: 202 })
    }
  } })
  try {
    await withDaemon(() => ({ url: http.url.origin, timeout_ms: 30_000 }), run)
  } finally {
    http.stop(true)
  }
}

async function withDaemon(server: (home: string) => object, run: (fixture: Fixture) => Promise<void>) {
  const home = mkdtempSync("/tmp/pylon-mcp-life-")
  const ws = join(home, "ws"), socket = join(home, "d"), config = join(home, "config.json")
  mkdirSync(ws)
  writeFileSync(config, JSON.stringify({ mcpServers: { local: server(home) } }))
  const daemon = Bun.spawn([join(cliBinary, "../pylond"), "--home", home, "--workspace", ws, "--socket", socket], {
    env: { ...process.env, HOME: home }, stdout: "ignore", stderr: "inherit",
  })
  const clients: DaemonClient[] = []
  async function connect(create: boolean) {
    const client = new DaemonClient({ socketPath: socket, workspace: ws, homeDir: home, autoSpawn: false })
    clients.push(client)
    await client.connect()
    const snapshot = client.waitForEvent(e => e.type === "session.snapshot" && e.session_id === "life")
    if (create) client.createSession("MCP lifecycle", "life")
    else client.attachSession("life")
    await snapshot
    return client
  }
  try {
    const client = await connect(true)
    const ready = state(client, "ready")
    client.mcpList()
    await ready
    await run({
      client, daemon, peer: () => connect(false),
      removeServer: () => writeFileSync(config, JSON.stringify({ mcpServers: {} })),
    })
  } finally {
    for (const c of clients) c.close()
    if (daemon.exitCode === null) daemon.kill("SIGKILL")
    await daemon.exited
    rmSync(home, { recursive: true, force: true })
  }
}

async function within<T>(promise: Promise<T>, phase: string) {
  let timer: Timer | undefined
  try {
    return await Promise.race([promise, new Promise<never>((_, reject) => {
      timer = setTimeout(() => reject(new Error("Timed out waiting for " + phase)), 5_000)
    })])
  } finally {
    clearTimeout(timer)
  }
}

function state(client: DaemonClient, status: string) {
  return client.waitForEvent(e => e.type === "mcp.state" &&
    (e.payload.servers as { name: string; status: string }[]).some(s => s.name === "local" && s.status === status))
}

function ping(client: DaemonClient, key: string) {
  const done = client.waitForEvent(e => e.type === "mcp.call_end" && e.payload.tool === "ping")
  const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
  client.submitPrompt('!print(await mcp.call("local", "ping", {"key": "' + key + '"}))')
  return Promise.all([done, idle]).then(([event]) => event.payload)
}

test("an expired HTTP session gets one fresh handshake and one replay of the original call", async () => {
  const requests: Array<[string, string | null]> = []
  const handshakes: Array<string | null> = []
  await withServer((req, call) => {
    const sid = req.headers.get("Mcp-Session-Id")
    if (call.method === "initialize") handshakes.push(sid)
    if (call.method !== "tools/call") return
    const key = call.params!.arguments!.key
    requests.push([key, sid])
    if (sid === "session-1" || key === "expired-again") return new Response(null, { status: 404 })
  }, async ({ client }) => {
    expect((await ping(client, "once")).ok).toBe(true)
    const failure = await ping(client, "expired-again")
    expect(failure.ok).toBe(false)
    expect(String(failure.error)).toContain("InvalidSession")
    expect(requests).toEqual([
      ["once", "session-1"], ["once", "session-2"],
      ["expired-again", "session-2"], ["expired-again", "session-3"],
    ])
    expect(handshakes).toEqual([null, null, null])
  })
}, 18_000)

for (const control of ["disable", "reconnect"] as const) {
  test(control + " interrupts an outstanding HTTP request before the server returns", async () => {
    const entered = Promise.withResolvers<void>(), release = Promise.withResolvers<void>()
    const sessions: Array<string | null> = []
    try {
      await withServer((req, call) => {
        if (call.method !== "tools/call") return
        sessions.push(req.headers.get("Mcp-Session-Id"))
        if (call.params!.arguments!.key === "held") {
          entered.resolve()
          return release.promise.then(() => reply(call, { content: [] }))
        }
      }, async ({ client }) => {
        const call = ping(client, "held")
        await Promise.race([within(entered.promise, "tool request"), call.then(() => { throw new Error("held call finished early") })])
        const changed = state(client, control === "disable" ? "disabled" : "ready")
        if (control === "disable") client.mcpSetEnabled("local", false)
        else client.mcpReconnect("local")
        const [result] = await Promise.all([call, changed])
        expect(result.ok).toBe(false)
        expect(String(result.error)).toContain("closed")
        if (control === "disable") {
          const ready = state(client, "ready")
          client.mcpSetEnabled("local", true)
          await ready
        }
        expect((await ping(client, "next")).ok).toBe(true)
        expect(sessions).toEqual(["session-1", "session-2"])
      })
    } finally { release.resolve() }
  }, 15_000)
}

test("a newer reconnect can finish while the preceding handshake is still held at the server", async () => {
  const entered = Promise.withResolvers<void>(), release = Promise.withResolvers<void>()
  const sessions: Array<string | null> = []
  try {
    await withServer((req, call, session) => {
      if (call.method === "initialize" && session === 2) {
        entered.resolve()
        return release.promise.then(() => new Response(null, { status: 503 }))
      }
      if (call.method === "tools/call") sessions.push(req.headers.get("Mcp-Session-Id"))
    }, async ({ client }) => {
      client.mcpReconnect("local")
      await within(entered.promise, "request at HTTP fixture")
      const ready = state(client, "ready")
      client.mcpReconnect("local")
      await ready
      release.resolve()
      expect((await ping(client, "new")).ok).toBe(true)
      expect(sessions).toEqual(["session-3"])
    })
  } finally { release.resolve() }
}, 15_000)

test("two clients can reload a removed server with an active HTTP call and then shut down", async () => {
  const entered = Promise.withResolvers<void>(), release = Promise.withResolvers<void>()
  const closing = Promise.withResolvers<void>(), finishClose = Promise.withResolvers<void>()
  let deletes = 0
  try {
    await withServer((_req, call) => {
      if (call.method === "tools/call") {
        entered.resolve()
        return release.promise.then(() => reply(call, { content: [] }))
      }
      if (call.method === "DELETE") {
        deletes++
        closing.resolve()
        return finishClose.promise.then(() => new Response(null, { status: 204 }))
      }
    }, async ({ client, peer, removeServer, daemon }) => {
      const other = await peer()
      const call = ping(client, "held")
      await Promise.race([within(entered.promise, "tool request"), call.then(() => { throw new Error("held call finished early") })])
      removeServer()
      const first = client.waitForEvent(e => e.type === "workspace.reloaded")
      client.send("workspace.reload")
      await within(closing.promise, "session DELETE")
      const second = other.waitForEvent(e => e.type === "workspace.reloaded")
      other.send("workspace.reload")
      finishClose.resolve()
      const [result] = await Promise.all([call, first, second])
      expect(result.ok).toBe(false)
      expect(deletes).toBe(1)
      daemon.kill("SIGTERM")
      expect(await daemon.exited).toBe(0)
    })
  } finally { release.resolve(); finishClose.resolve() }
}, 15_000)

test("stdio exit releases concurrent calls and the replacement handles tool notifications", async () => {
  await withDaemon(home => ({
    command: process.execPath,
    args: [join(import.meta.dir, "fixtures/mock_mcp_server.ts")],
    env: { MOCK_MCP_CRASH_MARKER: join(home, "first-exit") },
  }), async ({ client, daemon }) => {
    const failed = state(client, "failed")
    const slow = client.waitForEvent(e => e.type === "mcp.call_end" && e.payload.tool === "slow_tool")
    const crash = client.waitForEvent(e => e.type === "mcp.call_end" && e.payload.tool === "crash_once")
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
    client.submitPrompt(`!import asyncio
async def crash():
    await asyncio.sleep(.2)
    return await mcp.call("local", "crash_once", {})
await asyncio.gather(mcp.call("local", "slow_tool", {"delay_ms": 30000}), crash(), return_exceptions=True)`)
    const [held, exiting] = await Promise.all([slow, crash, failed, idle])
    for (const event of [held, exiting]) {
      expect(event.payload.ok).toBe(false)
      expect(String(event.payload.error)).toContain("mock server crashed intentionally")
    }

    const changed = client.waitForEvent(e => e.type === "mcp.state" &&
      (e.payload.servers as { tools: Array<{ name: string }> }[]).some(s => s.tools.some(t => t.name === "dynamic_tool")))
    const result = client.waitForEvent(e => e.type === "mcp.call_end" && e.payload.tool === "trigger_list_changed")
    client.submitPrompt('!await mcp.call("local", "trigger_list_changed", {})')
    const [end] = await Promise.all([result, changed])
    expect(end.payload.ok).toBe(true)
    daemon.kill("SIGTERM")
    expect(await within(daemon.exited, "daemon shutdown")).toBe(0)
  })
}, 15_000)

test("shutdown during a reload finishes even if the HTTP server holds its session DELETE", async () => {
  const closing = Promise.withResolvers<void>(), release = Promise.withResolvers<void>()
  let deletes = 0
  try {
    await withServer((_req, call) => {
      if (call.method === "DELETE") {
        deletes++
        closing.resolve()
        return release.promise.then(() => new Response(null, { status: 204 }))
      }
    }, async ({ client, removeServer, daemon }) => {
      removeServer()
      client.send("workspace.reload")
      await within(closing.promise, "reload to close its session")
      daemon.kill("SIGTERM")
      expect(await within(daemon.exited, "daemon shutdown")).toBe(0)
      expect(deletes).toBe(1)
    })
  } finally { release.resolve() }
}, 12_000)

function pausedStdio(timeout_ms: number) {
  return (home: string) => {
    const server = join(home, "paused.py")
    writeFileSync(server, `
import json, sys, time
for line in sys.stdin:
    request = json.loads(line)
    if "id" not in request:
        continue
    method = request["method"]
    result = {
        "initialize": {"protocolVersion":"2025-03-26","capabilities":{"tools":{}},"serverInfo":{"name":"mock","version":"1"}},
        "tools/list": {"tools":[{"name":"ping","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":True}}]},
        "tools/call": {"content":[{"type":"text","text":"pong"}]},
    }[method]
    print(json.dumps({"id":request["id"], "jsonrpc":"2.0", "result":result}), flush=True)
    if method == "tools/list":
        time.sleep(10)
`)
    return { command: "python3", args: [server], timeout_ms }
  }
}

test("stdio timeout includes writing a request larger than the pipe buffer", async () => {
  await withDaemon(pausedStdio(1000), async ({ client }) => {
    const done = client.waitForEvent(e => e.type === "mcp.call_end", 5000)
    client.submitPrompt('!await mcp.call("local", "ping", {"key": "x" * 512000})')
    const { payload } = await done
    expect(payload.ok).toBe(false)
    expect(payload.error).toContain("timed out")
    expect(payload.duration_ms).toBeLessThan(3000)
  })
}, 15_000)

test("a blocked stdio write releases the call on interrupt or server removal", async () => {
  for (const action of ["interrupt", "remove"]) {
    await withDaemon(pausedStdio(30_000), async ({ client, removeServer }) => {
      const started = client.waitForEvent(e => e.type === "mcp.call_start")
      const done = client.waitForEvent(e => e.type === "mcp.call_end", 5000)
      client.submitPrompt('!await mcp.call("local", "ping", {"key": "x" * 512000})')
      await started
      await Bun.sleep(100)
      if (action === "interrupt") client.interruptStream()
      else {
        removeServer()
        const reloaded = client.waitForEvent(e => e.type === "workspace.reloaded", 5000)
        client.send("workspace.reload")
        await reloaded
      }
      expect((await done).payload.ok).toBe(false)
    })
  }
}, 20_000)
