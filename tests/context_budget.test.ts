import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"

type Item = { role?: string; content?: string; type?: string; call_id?: string; encrypted_content?: string }
type RequestBody = { input: Item[]; model: string; tools?: unknown[]; instructions: string }
const session = "context-budget"
const constraint = "Never edit src/private.ts. 保留这个限制。"
const nativeItems = [{ type: "message", role: "user", content: constraint }, { type: "compaction", encrypted_content: "opaque-state" }]

async function fixture(mode: "portable" | "native" | "rejected" | "overflow") {
  const root = mkdtempSync(join(tmpdir(), "pylon-budget-"))
  const home = join(root, "home")
  const workspace = join(root, "ws")
  const socketPath = join(root, "sock")
  mkdirSync(home)
  mkdirSync(workspace)
  const turns: RequestBody[] = []
  const summaries: RequestBody[] = []
  const native: RequestBody[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const body = await req.json() as RequestBody
      if (new URL(req.url).pathname === "/v1/responses/compact") {
        native.push(body)
        if (mode === "rejected") return new Response("unsupported", { status: 404 })
        return Response.json({ output: nativeItems, usage: { input_tokens: 44, output_tokens: 7 } })
      }
      const helper = !body.tools
      const calls = !helper && body.input.at(-1)?.content === "run tools"
      ;(helper ? summaries : turns).push(body)
      if (mode === "overflow" && !helper && turns.length === 2) {
        return Response.json({ error: { code: "context_length_exceeded", message: "context_length_exceeded" } }, { status: 400 })
      }
      const events: unknown[] = []
      if (calls) {
        for (const id of ["a", "b"]) {
          const item = { type: "function_call", id: "fc_" + id, call_id: id, name: "python_repl", arguments: JSON.stringify({ code: "print(42)" }) }
          events.push({ type: "response.output_item.added", item: { ...item, arguments: "" } }, { type: "response.output_item.done", item })
        }
      } else {
        events.push({ type: "response.output_text.delta", delta: helper ? "Portable summary." : "Done." })
      }
      events.push({ type: "response.completed", response: { usage: { input_tokens: calls ? 32000 : 30, output_tokens: 3 } } })
      return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
    },
  })
  writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "test", model: "mock", base_url: mock.url.href + "v1" }))
  const spawn = () => Bun.spawn([resolve(import.meta.dir, "../zig/zig-out/bin/pylond"), "--socket", socketPath, "--home", home,
    "--workspace", workspace, "--python-script", resolve(import.meta.dir, "../python/ptc_worker/runtime.py")], {
    stdout: "ignore", stderr: "inherit",
    env: { ...process.env, HOME: root, PYLON_CONTEXT_WINDOW: "40000", PYLON_MAX_OUTPUT_TOKENS: "5000",
      PYLON_AUTO_COMPACT_TOKENS: "31000", PYLON_NATIVE_COMPACT: mode === "portable" || mode === "overflow" ? "0" : "1" },
  })
  const connect = () => new DaemonClient({ homeDir: home, workspace, socketPath })
  let proc = spawn()
  let client = connect()
  async function attach(create: boolean) {
    await client.connect()
    const snap = client.waitForEvent(e => e.type === "session.snapshot" && e.session_id === session)
    if (create) client.createSession("Budget", session)
    else client.attachSession(session)
    await snap
  }
  async function stop() {
    client.close()
    proc.kill("SIGKILL")
    await proc.exited
  }
  async function close() {
    await stop()
    await mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
  async function action(send: () => void) {
    const result = client.waitForEvent(e => e.type === "error" || (e.type === "daemon.status" && e.payload.state === "idle"), 15000)
    send()
    const event = await result
    if (event.type === "error") throw Error(String(event.payload.message))
  }
  try { await attach(true) } catch (err) { await close(); throw err }
  return {
    turns, summaries, native, close,
    async trace() {
      const result = client.waitForEvent(e => e.type === "session.trace_result")
      client.send("session.trace", { session_id: session })
      return (await result).payload.entries as Array<Record<string, unknown>>
    },
    prompt: (text: string) => action(() => client.submitPrompt(text)),
    compact: (focus = "") => action(() => client.send("compact.run", { focus })),
    async restart() {
      await stop()
      proc = spawn()
      client = connect()
      await attach(false)
    },
    async switchModel() {
      const changed = client.waitForEvent(e => e.type === "config.snapshot" && e.payload.model === "different")
      client.setConfig({ model: "different" })
      await changed
    },
  }
}

test("reported input triggers auto compaction with complete parallel tools, then manual reset survives reload", async () => {
  const f = await fixture("portable")
  try {
    await f.prompt(constraint)
    await f.prompt("run tools")
    expect(f.summaries).toHaveLength(1)
    const compact = (await f.trace()).find(e => e.type === "compaction")
    expect(compact).toMatchObject({ threshold_tokens: 31000, estimated_tokens: expect.any(Number) })
    expect(compact).not.toHaveProperty("retained")
    const input = f.turns.at(-1)!.input
    expect(input[0]?.content).toContain(constraint)
    expect(input.filter(i => i.call_id).map(i => [i.type, i.call_id])).toEqual([
      ["function_call", "a"], ["function_call", "b"], ["function_call_output", "a"], ["function_call_output", "b"],
    ])
    await f.restart()
    await f.prompt("next")
    expect(f.turns.at(-1)!.input.slice(0, input.length)).toEqual(input)
    await f.compact("retain paths")
    expect(f.summaries.at(-1)?.input.at(-1)?.content).toBe("retain paths")
    await f.restart()
    await f.prompt("continue")
    const reset = f.turns.at(-1)!.input
    expect(reset).toHaveLength(2)
    expect(reset[0]?.content).toContain("Portable summary.")
    expect(reset[0]?.content).toContain(constraint)
    expect(f.native).toHaveLength(0)
  } finally { await f.close() }
}, 30000)

test("native Responses compaction replays its entire output after reload and falls back on model switch", async () => {
  const f = await fixture("native")
  try {
    await f.prompt(constraint)
    await f.compact()
    expect(f.native).toHaveLength(1)
    expect(f.native[0]!.input[0]?.content).toBe(constraint)
    const trace = await f.trace()
    expect(trace.find(e => e.type === "compaction")).not.toHaveProperty("native")
    expect(JSON.stringify(trace)).not.toContain("opaque-state")
    await f.restart()
    await f.prompt("same model")
    expect(f.turns.at(-1)!.input).toEqual([...nativeItems, { role: "user", content: "same model" }])
    await f.switchModel()
    await f.prompt("different model")
    const switched = f.turns.at(-1)!.input
    expect(switched[0]?.content).toContain("Portable summary.")
    expect(switched[0]?.content).toContain(constraint)
    expect(JSON.stringify(switched)).not.toContain("opaque-state")
  } finally { await f.close() }
}, 20000)

test("unsupported compact endpoint leaves a usable portable summary", async () => {
  const f = await fixture("rejected")
  try {
    await f.prompt(constraint)
    await f.compact()
    await f.prompt("continue")
    expect(f.native).toHaveLength(1)
    const input = f.turns.at(-1)!.input
    expect(input).toHaveLength(2)
    expect(input[0]?.content).toContain("Portable summary.")
    expect(input[0]?.content).toContain(constraint)
  } finally { await f.close() }
}, 20000)

test("unexpected provider overflow compacts once and resumes the active request", async () => {
  const f = await fixture("overflow")
  try {
    await f.prompt(constraint)
    await f.prompt("keep working")
    expect(f.turns).toHaveLength(3)
    expect(f.summaries).toHaveLength(1)
    const recovered = f.turns[2]!.input
    expect(recovered[0]?.content).toContain("Portable summary.")
    expect(recovered[0]?.content).toContain(constraint)
    expect(recovered.at(-1)?.content).toBe("keep working")
  } finally { await f.close() }
}, 20000)
