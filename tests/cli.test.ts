import { cliBinary } from "./helpers/cli"
import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { spawn } from "node:child_process"
import { createInterface } from "node:readline"
import { createServer } from "node:net"
import { Readable, Writable } from "node:stream"
import { client as acpClient, ndJsonStream } from "@agentclientprotocol/sdk"
import { join } from "node:path"
import type { DaemonEnvelope } from "./helpers/protocol"

// Set PYLON_CLI_BINARY to run the same subprocess contracts against a compiled release.
const entry = [cliBinary]
const limit = 30_000

describe("CLI entry", () => {
  let root: string
  let workspace: string
  let env: NodeJS.ProcessEnv
  type ModelItem = { content?: string | Array<{ text?: string }>; type?: string; role?: string; call_id?: string }
  function messageText(item?: ModelItem) {
    const value = item?.content
    return Array.isArray(value) ? value.map(part => part.text ?? "").join("") : value
  }
  const requests: ModelItem[][] = []
  const heldTurns = new Map<string, { entered: PromiseWithResolvers<void>; release: PromiseWithResolvers<void> }>()
  function hold(prompt: string) {
    const gate = { entered: Promise.withResolvers<void>(), release: Promise.withResolvers<void>() }
    heldTurns.set(prompt, gate)
    return gate
  }
  const interruptRequest = Promise.withResolvers<void>()
  let mock: ReturnType<typeof Bun.serve>

  beforeAll(() => {
    root = mkdtempSync("/tmp/pylon-cli-")
    workspace = join(root, "workspace")
    const home = join(root, "home")
    mkdirSync(workspace)
    mkdirSync(home)
    env = { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: join(root, "d.sock") }
    mock = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      async fetch(request) {
        if (request.method !== "POST" || new URL(request.url).pathname !== "/v1/responses") {
          throw new Error(`Unexpected model request: ${request.method} ${request.url} ${request.headers.get("user-agent")}`)
        }
        const { input } = await request.json() as { input: ModelItem[] }
        const prompt = messageText(input.at(-1))
        requests.push(input)
        const held = heldTurns.get(prompt ?? "")
        if (held) {
          held.entered.resolve()
          await held.release.promise
        }
        if (prompt === "interrupt-me") {
          interruptRequest.resolve()
          await Bun.sleep(400)
        }
        if (prompt === "fail") return new Response('{"error":{"message":"CLI fixture rejection"}}', { status: 401 })
        const delta = input.at(-1)?.type === "function_call_output" ? "final answer" : `reply=${prompt} history=${input.length}`
        const events: unknown[] = prompt === "only-final"
          ? [{ type: "response.output_item.done", item: { type: "message", role: "assistant", content: [{ type: "output_text", text: "final only" }] } }]
          : [{ type: "response.output_text.delta", delta }]
        if (prompt === "use-tool" || prompt === "hold-tool-step" || prompt === "rpc-edit") {
          const item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "python_repl", arguments: "" }
          events.push({ type: "response.output_item.added", item })
          events.push({ type: "response.output_item.done", item: { ...item, arguments: JSON.stringify({ code: prompt === "rpc-edit" ? 'fs.write("rpc-change.txt", "new")' : "1+1" }) } })
        }
        events.push({ type: "response.completed", response: { usage: { input_tokens: 3, output_tokens: 2 } } })
        return new Response(events.map(e => `data: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "Content-Type": "text/event-stream" } })
      },
    })
    writeFileSync(join(home, "config.json"), JSON.stringify({ base_url: `${mock.url.origin}/v1`, api_key: "local-fixture", model: "cli-mock" }))
  })

  afterAll(async () => {
    const pidFile = env.PYLON_SOCK + ".pid"
    if (existsSync(pidFile)) {
      process.kill(Number(readFileSync(pidFile, "utf8")), "SIGTERM")
      for (let i = 0; i < 100 && existsSync(pidFile); i++) await Bun.sleep(25)
    }
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  })

  async function cli(args: string[], stdin = "", cwd = workspace) {
    const proc = Bun.spawn([...entry, ...args], { cwd, env, stdin: new Blob([stdin]), stdout: "pipe", stderr: "pipe", timeout: 15_000 })
    const [code, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
    return { code, out, err }
  }

  function rpc(cwd: string, args = ["rpc"]) {
    const proc = spawn(entry[0]!, [...entry.slice(1), ...args], { cwd, env, stdio: "pipe", timeout: 15_000 })
    const lines = createInterface({ input: proc.stdout, crlfDelay: Infinity })[Symbol.asyncIterator]()
    const exit = new Promise<number | null>(resolve => proc.once("exit", resolve))
    let stderr = ""
    proc.stderr.on("data", chunk => { stderr += chunk })
    return {
      proc, exit,
      send(type: string, payload: Record<string, unknown> = {}) {
        proc.stdin.write(JSON.stringify({ type, payload }) + "\n")
      },
      async until(type: string): Promise<DaemonEnvelope> {
        while (true) {
          const line = await lines.next()
          if (line.done) throw new Error(`RPC closed before ${type}: ${stderr}`)
          const event: DaemonEnvelope = JSON.parse(line.value)
          if (event.type === "error") throw new Error(String(event.payload.message))
          if (event.type === type) return event
        }
      },
    }
  }

  test("local RPC forwards native MCP trust, pending approvals and model output across a detach", async () => {
    const ws = join(root, "rpc-project")
    mkdirSync(ws)
    let projectRequests = 0
    const mcp = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch() {
      projectRequests++
      return new Response("untrusted fixture", { status: 400 })
    } })
    writeFileSync(join(ws, ".mcp.json"), JSON.stringify({ mcpServers: { project_fixture: { url: mcp.url.href } } }))
    const first = rpc(ws)
    let second: ReturnType<typeof rpc> | undefined
    try {
      first.send("workspace.select", { path: ws })
      expect((await first.until("workspace.selected")).seq).toBe(0)
      first.send("session.create", { session_id: "rpc-fixture" })
      const trust = await first.until("mcp.trust_request")
      expect(trust.payload.server).toBe("project_fixture")
      expect(projectRequests).toBe(0)
      first.send("mcp.trust", { server: "project_fixture", decision: "reject" })
      first.send("prompt.submit", { text: "rpc-edit" })
      const approval = await first.until("approval.request")
      expect(approval.session_id).toBe("rpc-fixture")
      expect(typeof approval.payload.call_id).toBe("string")
      expect(existsSync(join(ws, "rpc-change.txt"))).toBe(false)
      first.proc.stdin.end()
      expect(await first.exit).toBe(0)

      second = rpc(ws, ["--mode", "rpc"])
      second.send("session.attach", { session_id: "rpc-fixture" })
      expect((await second.until("session.snapshot")).payload.busy).toBe(true)
      const pending = await second.until("approval.request")
      expect(pending.payload.call_id).toBe(approval.payload.call_id)
      second.send("approval.resolve", { call_id: pending.payload.call_id, decision: "reject", feedback: "RPC fixture rejects edit" })
      // The attach replay includes the text preceding the tool call; approval.request
      // above marks the end of replay, so this answer is the live continuation.
      expect((await second.until("llm.text_done")).payload.text).toBe("final answer")
      expect((await second.until("turn.finished")).payload.outcome).toBe("completed")
      expect(existsSync(join(ws, "rpc-change.txt"))).toBe(false)
      expect(projectRequests).toBe(0)
      second.proc.stdin.end()
      expect(await second.exit).toBe(0)
    } finally {
      first.proc.kill()
      second?.proc.kill()
      mcp.stop(true)
    }
  }, limit)

  test("RPC drains piped synchronous replies at EOF and reports malformed input on stderr", async () => {
    const run = await cli(["rpc"], '{"type":"session.list"}\n{"type":"rpc.flush","request_id":"caller"}')
    expect(run.code).toBe(0)
    expect(run.err).toBe("")
    const events = run.out.trim().split("\n").map(line => JSON.parse(line))
    expect(events.map(e => e.type)).toEqual(["session.list_result", "rpc.flushed"])
    expect(events[1].payload.request_id).toBe("caller")
    const bad = await cli(["rpc"], "bad JSON\n")
    expect(bad.code).toBe(1)
    expect(bad.err).toContain("Invalid RPC input")
    expect(bad.out).toBe("")
    const unsupported = await cli(["rpc"], '{"version":2,"type":"session.create","payload":{"session_id":"rpc-v2"}}\n')
    expect(unsupported.code).toBe(1)
    expect(unsupported.err).toContain("Unsupported RPC protocol version")
    expect(unsupported.out).toBe("")
    expect(existsSync(join(root, "home", "sessions", "rpc-v2.jsonl"))).toBe(false)
  }, limit)

  test("RPC EOF drains a synchronous vars.request that takes longer than five seconds", async () => {
    const socketPath = join(root, "slow-vars.sock")
    const commands: string[] = []
    const snapshot = { type: "vars.snapshot", seq: 0, session_id: "fixture", payload: { vars: [] } }
    const server = createServer(socket => {
      createInterface({ input: socket }).on("line", line => {
        const { type, payload } = JSON.parse(line)
        commands.push(type)
        if (type === "workspace.select") socket.write('{"type":"workspace.selected","seq":0,"payload":{}}\n')
        if (type === "rpc.flush") {
          // Both commands are on the socket, but the daemon is still handling vars.request.
          setTimeout(() => {
            if (socket.destroyed) return
            socket.write(JSON.stringify(snapshot) + "\n")
            socket.write(JSON.stringify({ type: "rpc.flushed", seq: 0, payload }) + "\n")
          }, 5500)
        }
      })
    })
    await new Promise<void>(resolve => server.listen(socketPath, resolve))
    try {
      const run = await cli(["--daemon-socket", socketPath, "rpc"], '{"type":"vars.request"}\n')
      expect(commands).toEqual(["workspace.select", "vars.request", "rpc.flush"])
      expect(run).toEqual({ code: 0, err: "", out: JSON.stringify(snapshot) + "\n" })
    } finally {
      server.close()
    }
  }, limit)

  test("RPC reports daemon disconnect even when the controller keeps stdin open", async () => {
    const socketPath = join(root, "disconnect.sock")
    const server = createServer(socket => {
      const lines = createInterface({ input: socket })
      lines.on("line", line => {
        if (JSON.parse(line).type === "workspace.select") {
          socket.write('{"type":"workspace.selected","seq":0,"session_id":null,"payload":{}}\n')
        } else socket.end()
      })
    })
    await new Promise<void>(resolve => server.listen(socketPath, resolve))
    const proc = spawn(entry[0]!, [...entry.slice(1), "rpc"], {
      cwd: workspace, env: { ...env, PYLON_SOCK: socketPath }, stdio: "pipe", timeout: 5000,
    })
    try {
      let stderr = ""
      proc.stderr.on("data", data => { stderr += data })
      const exit = new Promise<number | null>(resolve => proc.once("exit", resolve))
      proc.stdin.write('{"type":"config.get"}\n')
      expect(await exit).toBe(1)
      expect(stderr).toContain("connection to pylond was lost")
    } finally {
      proc.kill()
      server.close()
    }
  }, limit)

  test("an ACP editor starts a session and receives the actual streamed response", async () => {
    const proc = spawn(entry[0]!, [...entry.slice(1), "acp"], { cwd: workspace, env, stdio: "pipe" })
    const output: string[] = []
    const updates: string[] = []
    const app = acpClient({ name: "test-editor" })
    app.onNotification("session/update", ({ params }) => {
      updates.push(params.update.sessionUpdate)
      if (params.update.sessionUpdate === "agent_message_chunk" && params.update.content.type === "text") output.push(params.update.content.text)
    })
    try {
      await app.connectWith(ndJsonStream(Writable.toWeb(proc.stdin) as WritableStream<Uint8Array>,
        Readable.toWeb(proc.stdout) as unknown as ReadableStream<Uint8Array>), async agent => {
        const initialized = await agent.request("initialize", { protocolVersion: 1, clientCapabilities: {} })
        expect(initialized.agentInfo?.name).toBe("pylon")
        const { sessionId } = await agent.request("session/new", { cwd: workspace, mcpServers: [] })
        const prompt = async (text: string) => agent.request("session/prompt", { sessionId, prompt: [{ type: "text", text }] })
        expect((await prompt("!literal")).stopReason).toBe("end_turn")
        expect(output.join("")).toBe("reply=!literal history=1")
        output.length = 0
        expect((await prompt("only-final")).stopReason).toBe("end_turn")
        expect(output).toEqual(["final only"])
        expect((await prompt("use-tool")).stopReason).toBe("end_turn")
        expect(updates).toContain("tool_call")
        expect(updates).toContain("tool_call_update")
        await agent.request("session/close", { sessionId })
        expect((await agent.request("session/list", { cwd: workspace })).sessions.map(s => s.sessionId)).toContain(sessionId)
        updates.length = 0
        output.length = 0
        await agent.request("session/load", { sessionId, cwd: workspace, mcpServers: [] })
        expect(updates).toContain("user_message_chunk")
        expect(output.join("")).toContain("final answer")
        expect((await prompt("after-editor-reload")).stopReason).toBe("end_turn")
        expect(requests.at(-1)?.some(item => item.content === "!literal")).toBe(true)
        await agent.request("session/close", { sessionId })
      })
    } finally { proc.kill() }
  }, limit)

  test("reads stdin, emits live JSONL and continues only the selected session", async () => {
    const prompt = "line one\n第二行"
    const one = await cli(["exec", "--jsonl", "-"], prompt)
    expect(one.err).toBe("")
    expect(one.code).toBe(0)
    const events: DaemonEnvelope[] = one.out.trimEnd().split("\n").map(line => JSON.parse(line))
    const sid = events[0]!.session_id!
    expect(events.every(e => e.session_id === sid)).toBe(true)
    expect(events.find(e => e.type === "user.message")?.payload.text).toBe(prompt)
    expect(events.find(e => e.type === "llm.text_delta")?.payload.delta).toContain("第二行")
    expect(events.find(e => e.type === "turn.finished")?.payload.outcome).toBe("completed")
    expect(await cli(["--print", "--session", sid], "next")).toEqual({ code: 0, out: "reply=next history=3\n", err: "" })
    expect(await cli(["-p", "separate", "prompt"])).toEqual({ code: 0, out: "reply=separate prompt history=1\n", err: "" })
    const status = await cli(["session", "status", sid, "--json"])
    expect(status.code).toBe(0)
    expect(JSON.parse(status.out)).toMatchObject({ session_id: sid, busy: false, turn_count: 2 })
    const other = join(root, "other")
    mkdirSync(other)
    expect(JSON.parse((await cli(["session", "list", "--json"], "", other)).out)).toEqual([])
    const all = await cli(["sessions", "--all", "--json"], "", other)
    expect(JSON.parse(all.out)).toContainEqual(expect.objectContaining({ id: sid }))
  }, limit)

  test("trace serves the local browser application and a recorded tool round trip", async () => {
    const seed = await cli(["exec", "--jsonl", "use-tool"])
    expect(seed.code).toBe(0)
    const id = JSON.parse(seed.out.split("\n")[0]!).session_id
    const viewer = spawn(entry[0]!, [...entry.slice(1), "trace", "--no-open"], { cwd: workspace, env, stdio: "pipe", timeout: 15_000 })
    const output = createInterface({ input: viewer.stdout })
    try {
      const first = await output[Symbol.asyncIterator]().next()
      const address = String(first.value).match(/http:\/\/127\.0\.0\.1:\d+\//)?.[0]
      expect(address).toBeDefined()
      const base = new URL(address!)
      const html = await (await fetch(base)).text()
      expect(html).toContain("Trace viewer")
      const assets = Array.from(html.matchAll(/(?:src|href)="([^"#]+\.(?:js|css))"/g), m => m[1]!)
      expect(assets.length).toBeGreaterThanOrEqual(2)
      for (const asset of assets) expect((await fetch(new URL(asset, base))).status).toBe(200)
      const sessions = await (await fetch(new URL("api/sessions", base))).json()
      expect(sessions).toContainEqual(expect.objectContaining({ id }))
      const traceUrl = new URL(`api/sessions/${id}`, base)
      const trace = await (await fetch(traceUrl)).json()
      expect(trace.context).toMatchObject({ compactions: 0, usage: { inputTokens: 6, outputTokens: 4 } })
      expect(trace.context.historyBytes).toBeGreaterThan(0)
      expect(trace.steps).toContainEqual(expect.objectContaining({ kind: "python", status: "ok" }))
      expect(trace.steps.at(-1)).toMatchObject({ kind: "assistant", title: "final answer" })
      expect((await fetch(traceUrl, { headers: { Host: "example.test" } })).status).toBe(403)
      expect((await fetch(traceUrl, { method: "POST" })).status).toBe(405)
      expect((await fetch(new URL("?leaf=invalid", traceUrl))).status).toBe(400)
      expect((await fetch(new URL("?leaf=9007199254740992", traceUrl))).status).toBe(400)
      expect((await fetch(new URL("?leaf=9007199254740991", traceUrl))).status).toBe(400)
      expect((await fetch(new URL(`?leaf=${trace.selectedLeaf}`, traceUrl))).status).toBe(200)
      expect((await fetch(base, { headers: { Host: "example.test" } })).status).toBe(403)
      expect((await fetch(new URL("favicon.svg", base))).status).toBe(200)
      expect((await fetch(new URL("api/sessions/does-not-exist", base))).status).toBe(404)
    } finally {
      output.close()
      viewer.kill()
    }
  }, limit)

  test("trace scan reports recorded failures as JSON without attaching or creating sessions", async () => {
    const failed = await cli(["exec", "--jsonl", "fail"])
    expect(failed.code).toBe(1)
    const id = JSON.parse(failed.out.split("\n")[0]!).session_id
    const sessions = JSON.parse((await cli(["session", "list", "--json"])).out)
    const result = await cli(["trace", "scan", "--json"])
    expect(result.code).toBe(0)
    expect(result.err).toBe("")
    expect(JSON.parse(result.out)).toContainEqual(expect.objectContaining({
      id,
      problems: expect.arrayContaining([expect.objectContaining({ rule: "error", severity: "high" })]),
    }))
    expect(JSON.parse((await cli(["session", "list", "--json"])).out)).toEqual(sessions)
  }, limit)

  test("exports, imports, forks and renames from the CLI without opening a TUI", async () => {
    const seed = await cli(["--mode", "json", "archive-cli"])
    const id = JSON.parse(seed.out.split("\n")[0]!).session_id
    const path = join(workspace, "cli archive.jsonl")
    expect((await cli(["session", "export", id, path])).out.trim()).toBe(path)
    const imported = (await cli(["session", "import", path])).out.trim()
    expect(imported).not.toBe(id)
    const copy = (await cli(["session", "fork", imported, "other approach"])).out.trim()
    expect(copy).not.toBe(imported)
    expect((await cli(["session", "rename", copy, "release review"])).out.trim()).toBe("release review")
    expect(JSON.parse((await cli(["status", copy, "--json"])).out)).toMatchObject({ title: "release review", turn_count: 1 })
  }, limit)

  test("reports provider failures and can resume a session with a replayed error", async () => {
    const failed = await cli(["exec", "--jsonl", "fail"])
    expect(failed.code).toBe(1)
    expect(failed.err).toMatch(/401|fixture rejection/)
    const frames: DaemonEnvelope[] = failed.out.trim().split("\n").map(line => JSON.parse(line))
    expect(frames.find(e => e.type === "turn.finished")?.payload.outcome).toBe("failed")
    const retry = await cli(["print", "--session", frames[0]!.session_id!, "retry"])
    expect(retry.code).toBe(0)
    expect(retry.err).toBe("")
    expect(retry.out).toContain("reply=retry")
  }, limit)

  test("prints only the final answer after a tool round trip", async () => {
    const run = await cli(["exec", "use-tool"])
    expect(run.code).toBe(0)
    expect(run.out).toBe("final answer\n")
  }, limit)

  test("prints direct Python output and rejects a pending edit without hanging", async () => {
    const result = await cli(["exec", "!print(6 * 7)"])
    expect(result).toEqual({ code: 0, out: "42\n", err: "" })
    const denied = await cli(["exec", '!fs.write("approval.txt", "denied")'])
    expect(denied.code).toBe(1)
    expect(denied.err).toContain("Rejected approval")
    expect(existsSync(join(workspace, "approval.txt"))).toBe(false)
  }, limit)

  test("injects steering after the paired tool output, then runs queued turns in FIFO order", async () => {
    const gate = hold("hold-tool-step")
    const seed = await cli(["exec", "--jsonl", "create-control-session"])
    const sid = JSON.parse(seed.out.split("\n")[0]!).session_id
    const running = cli(["exec", "--session", sid, "--jsonl", "hold-tool-step"])
    const send = async (args: string[]) => {
      const result = await cli(["send", sid, "--json", ...args])
      expect(result.err).toBe("")
      expect(result.code).toBe(0)
      return JSON.parse(result.out).delivery
    }
    try {
      await Promise.race([gate.entered.promise, running.then(() => { throw Error("Turn ended before test gate") })])
      expect(await send(["--follow-up", "fifo-first"])).toBe("queued")
      expect(await send(["--follow-up", "fifo-second"])).toBe("queued")
      expect(await send(["--steer", "--message", "human steering"])).toBe("steer")
      expect((await cli(["exec", "--session", sid, "ordinary-busy-submit"])).code).toBe(1)
    } finally {
      gate.release.resolve()
    }
    const frames: DaemonEnvelope[] = (await running).out.trim().split("\n").map(line => JSON.parse(line))
    expect(frames.filter(e => e.type === "user.message").map(e => e.payload.text)).toEqual(["hold-tool-step", "human steering"])
    const steered = requests.find(r => r.at(-1)?.content === "human steering")!
    expect(steered.at(-1)?.role).toBe("user")
    expect(steered.at(-2)).toMatchObject({ type: "function_call_output", call_id: "call_1" })
    expect(steered.at(-3)).toMatchObject({ type: "function_call", call_id: "call_1" })
    for (let i = 0; i < 100 && !requests.some(r => r.at(-1)?.content === "fifo-second"); i++) await Bun.sleep(30)
    const final = requests.find(r => r.at(-1)?.content === "fifo-second")!
    expect(final.filter(i => i.role === "user").map(i => i.content)).toEqual([
      "create-control-session", "hold-tool-step", "human steering", "fifo-first", "fifo-second",
    ])
    expect(JSON.parse((await cli(["status", sid, "--json"])).out).turn_count).toBe(4)
  }, limit)

  test("send starts idle sessions, final-step steering continues the same turn, and stop discards pending input", async () => {
    const gate = hold("hold-final")
    const seed = await cli(["exec", "--jsonl", "seed-final"])
    const sid = JSON.parse(seed.out.split("\n")[0]!).session_id
    const send = async (...args: string[]) => JSON.parse((await cli(["send", sid, "--json", ...args])).out)
    expect(await send("hold-final")).toMatchObject({ delivery: "started" })
    try {
      await gate.entered.promise
      expect(await send("after-final")).toMatchObject({ delivery: "steer" })
    } finally {
      gate.release.resolve()
    }
    async function idle() {
      for (let i = 0; i < 50; i++) {
        const status = JSON.parse((await cli(["status", sid, "--json"])).out)
        if (!status.busy) return status
        await Bun.sleep(30)
      }
      throw Error("Session remained busy")
    }
    expect((await idle()).turn_count).toBe(2)
    expect(requests.some(r => r.at(-1)?.content === "after-final" && r.at(-2)?.role === "assistant")).toBe(true)
    const blocking = hold("stop-running")
    expect(await send("stop-running")).toMatchObject({ delivery: "started" })
    try {
      await blocking.entered.promise
      await send("--follow-up", "discard-followup")
      await send("--steer", "discard-steer")
      const result = await cli(["stop", sid, "--json"])
      expect(JSON.parse(result.out)).toEqual({ session_id: sid, was_busy: true, discarded: 2 })
    } finally {
      blocking.release.resolve()
    }
    expect((await idle()).turn_count).toBe(3)
    expect(requests.flat().some(item => messageText(item)?.startsWith("discard-"))).toBe(false)
    expect((await cli(["-r", sid, "-p", "after-stop"])).out).toContain("reply=after-stop")
    expect((await cli(["-c", "-p", "continue-latest"])).out).toContain("reply=continue-latest")
    for (const cmd of ["agents", "list"]) expect(JSON.parse((await cli([cmd, "--json"])).out)[0].id).toBe(sid)
  }, limit)

  test("SIGINT interrupts the attached turn and reports its outcome", async () => {
    const proc = Bun.spawn([...entry, "exec", "--jsonl", "interrupt-me"], {
      cwd: workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 15_000,
    })
    const output = new Response(proc.stdout).text()
    try {
      await Promise.race([interruptRequest.promise, proc.exited.then(() => { throw new Error("CLI exited before model request") })])
      proc.kill("SIGINT")
      expect(await proc.exited).toBe(130)
      const frames: DaemonEnvelope[] = (await output).trim().split("\n").map(line => JSON.parse(line))
      expect(frames.find(e => e.type === "turn.finished")?.payload.outcome).toBe("interrupted")
    } finally {
      if (proc.exitCode === null) proc.kill()
    }
  }, limit)

  test("send and stop target root sessions only", async () => {
    const run = await cli(["exec", "--jsonl", '!await rlm.gather(["child task"])'])
    expect(run.code).toBe(0)
    const frames: DaemonEnvelope[] = run.out.trim().split("\n").map(line => JSON.parse(line))
    const child = frames.find(e => e.type === "rlm.tree_update" && e.payload.nodes?.length)?.payload.nodes[0].session_id
    expect(typeof child).toBe("string")
    for (const args of [["send", child, "hello"], ["stop", child]]) {
      const result = await cli(args)
      expect(result.code).toBe(1)
      expect(result.err).toContain("RootSessionRequired")
    }
  }, limit)

  test("rejects unknown commands, missing sessions and empty stdin without entering the TUI", async () => {
    for (const args of [["typo"], ["resume", "missing"], ["exec"]]) {
      const result = await cli(args)
      expect(result.code).toBe(1)
      expect(result.out).toBe("")
      expect(result.err).toMatch(/Unknown command|Unknown session|Provide a prompt/)
    }
  }, limit)

  test("launches a budgeted goal and manages cron from a different client", async () => {
    const objective = "run-goal-once-marker"
    let screen = ""
    const proc = Bun.spawn([...entry, "--goal", objective, "--goal-token-budget", "1"], {
      cwd: workspace, env: { ...env, TERM: "xterm-256color" },
      terminal: { cols: 110, rows: 36, data(_tty, data) { screen += Buffer.from(data).toString() } },
    })
    try {
      for (let i = 0; i < 150 && !screen.includes(objective) && proc.exitCode === null; i++) await Bun.sleep(40)
      expect(screen).toContain(objective)
      const sessions = JSON.parse((await cli(["session", "list", "--json"])).out)
      const id = sessions.find((s: { first_prompt: string }) => s.first_prompt.includes(objective))?.id
      expect(id).toBeString()
      const goal = JSON.parse((await cli(["goal", id, "status", "--json"])).out).goal
      expect(goal).toMatchObject({ objective, max_tokens: 1 })
      const added = await cli(["schedule", "--json", "add", id, "cron", "30 9 * * FRI", "--", "inspect build"])
      const job = JSON.parse(added.out).schedules[0]
      expect(job).toMatchObject({ cron: "30 9 * * FRI", prompt: "inspect build" })
      for (const [action, status] of [["pause", "paused"], ["resume", "scheduled"]] as const) {
        expect(JSON.parse((await cli(["schedule", "--json", action, id, job.id])).out).schedules[0].status).toBe(status)
      }
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
    }
  }, limit)

  test("share gist sends the selected transcript to an unlisted gist through gh", async () => {
    const run = await cli(["exec", "--jsonl", "share-this-transcript"])
    const sid = JSON.parse(run.out.split("\n")[0]!).session_id
    const bin = join(root, "mock-gh")
    mkdirSync(bin)
    const capture = join(bin, "capture")
    writeFileSync(join(bin, "gh"), '#!/bin/sh\nprintf "%s\\n" "$@" > "$CAPTURE.args"\ncat > "$CAPTURE.md"\necho local-gist-marker\n', { mode: 0o755 })
    let screen = ""
    const proc = Bun.spawn([...entry, "resume", sid], {
      cwd: workspace, env: { ...env, TERM: "xterm-256color", PATH: bin + ":" + env.PATH, CAPTURE: capture },
      terminal: { cols: 120, rows: 40, data(_tty, data) { screen += Buffer.from(data).toString() } },
    })
    try {
      for (let i = 0; i < 150 && !screen.includes("share-this-transcript"); i++) await Bun.sleep(40)
      expect(screen).toContain("share-this-transcript")
      proc.terminal!.write("/share gist")
      await Bun.sleep(40)
      proc.terminal!.write("\r")
      for (let i = 0; i < 150 && !screen.includes("local-gist-marker"); i++) await Bun.sleep(40)
      expect(screen).toContain("local-gist-marker")
      expect(readFileSync(capture + ".args", "utf8").trim().split("\n")).toEqual(["gist", "create", "--filename", sid + ".md", "-"])
      expect(readFileSync(capture + ".md", "utf8")).toContain("reply=share-this-transcript")
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
    }
  }, limit)

  test("plain TUI launches start independent conversations", async () => {
    const prompts = ["first-launch-marker", "second-launch-marker"]
    for (const prompt of prompts) {
      let screen = ""
      const proc = Bun.spawn(entry, {
        cwd: workspace, env: { ...env, TERM: "xterm-256color" },
        terminal: { cols: 120, rows: 40, data(_tty, data) { screen += Buffer.from(data).toString() } },
      })
      try {
        for (let i = 0; i < 150 && !screen.includes("cli-mock"); i++) await Bun.sleep(40)
        expect(screen).toContain("cli-mock")
        proc.terminal!.write(prompt)
        await Bun.sleep(40)
        proc.terminal!.write("\r")
        for (let i = 0; i < 150 && !screen.includes(`reply=${prompt}`); i++) await Bun.sleep(40)
        expect(screen).toContain(`reply=${prompt}`)
        if (prompt === prompts[1]) expect(screen).not.toContain(prompts[0]!)
        const input = requests.find(items => items.at(-1)?.content === prompt)!
        expect(input.filter(item => item.role === "user").map(item => item.content)).toEqual([prompt])
      } finally {
        proc.kill()
        await proc.exited
        proc.terminal?.close()
      }
    }
  }, limit)

  test("resume opens the requested conversation in the real TUI", async () => {
    const first = await cli(["exec", "--jsonl", "resume-marker-123"])
    const sid = JSON.parse(first.out.split("\n")[0]!).session_id
    expect((await cli(["exec", "different-latest-marker"])).code).toBe(0)
    let screen = ""
    const proc = Bun.spawn([...entry, "resume", sid], {
      cwd: workspace, env: { ...env, TERM: "xterm-256color" },
      terminal: { cols: 120, rows: 40, data(_tty, data) { screen += Buffer.from(data).toString() } },
    })
    try {
      for (let i = 0; i < 150 && !screen.includes("resume-marker-123") && proc.exitCode === null; i++) await Bun.sleep(40)
      expect(screen).toContain("resume-marker-123")
      expect(screen).not.toContain("different-latest-marker")
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
    }
  }, limit)
})
