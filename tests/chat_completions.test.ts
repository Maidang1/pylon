import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

type Data = Record<string, any>
type RequestLog = { path: string, headers: Headers, body: Data }
const bin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const script = process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py")

function chunk(delta: Data, finish_reason: string | null = null) {
  return { choices: [{ index: 0, delta, finish_reason }] }
}

function sse(events: Data[], done = true) {
  const data = events.map(ev => `data: ${JSON.stringify(ev)}\n\n`).join("") + (done ? "data: [DONE]\n\n" : "")
  return new Response(data, { headers: { "content-type": "text/event-stream" } })
}

async function withChat(
  respond: (body: Data, index: number) => Response,
  run: (fixture: {
    requests: RequestLog[], turn: (text: string, options?: Data) => Promise<DaemonEnvelope[]>, restart: () => Promise<void>,
  }) => Promise<void>,
) {
  const root = mkdtempSync("/tmp/pylon-chat-")
  const home = join(root, "home"), ws = join(root, "work"), socketPath = join(root, "daemon.sock")
  mkdirSync(home)
  mkdirSync(ws)
  const requests: RequestLog[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const body = await req.json() as Data
      requests.push({ path: new URL(req.url).pathname, headers: req.headers, body })
      return respond(body, requests.length)
    },
  })
  const endpoint = mock.url.origin + "/v1"
  writeFileSync(join(home, "config.json"), JSON.stringify({
    provider: "chat_completions", base_url: endpoint, api_key: "fixture-chat", model: "chat-test", reasoning_effort: "high",
  }))
  const start = () => Bun.spawn([bin, "--home", home, "--workspace", ws, "--socket", socketPath, "--python-script", script], {
    env: { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, OPENAI_BASE_URL: endpoint, PYTHONDONTWRITEBYTECODE: "1" },
    stdout: "ignore", stderr: "inherit",
  })
  const events: DaemonEnvelope[] = []
  const client = () => new DaemonClient({ socketPath, workspace: ws, homeDir: home, daemonBin: bin, autoSpawn: false, onEvent: ev => events.push(ev) })
  let daemon = start(), c = client()
  async function connect(attach: boolean) {
    await c.connect()
    const snapshot = c.waitForEvent(e => e.type === "session.snapshot" && e.session_id === "chat", 15_000)
    if (attach) c.attachSession("chat")
    else c.createSession("Chat test", "chat")
    await snapshot
    const ready = c.waitForEvent(e => e.type === "mode.changed", 15_000)
    c.setMode("full_access")
    await ready
  }
  async function stop() {
    c.close()
    daemon.kill("SIGKILL")
    await daemon.exited
  }
  try {
    await connect(false)
    await run({
      requests,
      async turn(text, options = {}) {
        const before = events.length
        const done = c.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        c.send("prompt.submit", { text, ...options })
        await done
        return events.slice(before)
      },
      async restart() {
        await stop()
        daemon = start()
        c = client()
        await connect(true)
      },
    })
  } finally {
    await stop()
    await mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}

test("Chat Completions streams interleaved tools, moves images after all outputs and replays the same calls on restart", async () => {
  const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  const codeA = `import base64; display.image(base64.b64decode('${png}')); print('preview')`
  const codeB = "print(6 * 7)"
  const schema = { type: "object", properties: { ok: { type: "boolean" } }, required: ["ok"], additionalProperties: false }
  await withChat((_, n) => {
    if (n === 1) return sse([
      chunk({ role: "assistant", reasoning_content: "think", reasoning: "mirror", content: "Checking." }),
      chunk({ tool_calls: [0, 1].map(index => ({
        index, id: "call_" + index, type: "function", function: { name: "python_repl", arguments: '{"code":' },
      })) }),
      chunk({ tool_calls: [{ index: 1, function: { arguments: JSON.stringify(codeB) + "}" } }] }),
      chunk({ tool_calls: [{ index: 0, function: { arguments: JSON.stringify(codeA) + "}" } }] }),
      chunk({}, "tool_calls"),
      { choices: [], service_tier: "priority", usage: { prompt_tokens: 82, completion_tokens: 15,
        prompt_tokens_details: { cached_tokens: 8, cache_write_tokens: 2 }, completion_tokens_details: { reasoning_tokens: 7 } } },
    ])
    if (n === 2) return sse([chunk({ reasoning_text: "next", content: "All " }), chunk({ content: "done." }, "stop"),
      { choices: [], usage: { prompt_tokens: 90, completion_tokens: 5, prompt_cache_hit_tokens: 7 } }])
    return sse([chunk({ content: '{"ok":true}' }, "stop")], false)
  }, async ({ requests, turn, restart }) => {
    const events = await turn("inspect", { images: ["data:image/png;base64,AAAA"] })
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(requests).toHaveLength(2)
    for (const { path, headers, body } of requests) {
      expect(path).toBe("/v1/chat/completions")
      expect(headers.get("authorization")).toBe("Bearer fixture-chat")
      expect(headers.has("x-api-key")).toBe(false)
      expect(body).toMatchObject({ model: "chat-test", stream: true, stream_options: { include_usage: true },
        parallel_tool_calls: true, reasoning_effort: "high" })
      expect(body.tools[0]).toMatchObject({ type: "function", function: {
        name: "python_repl", parameters: { type: "object", required: ["code"] },
      } })
      expect(body.tools[0].function.type).toBeUndefined()
      expect(body.messages[0]).toMatchObject({ role: "system", content: expect.stringContaining("python_repl") })
      expect(body.messages[1]).toEqual({ role: "user", content: [
        { type: "text", text: "inspect" }, { type: "image_url", image_url: { url: "data:image/png;base64,AAAA" } },
      ] })
      expect(body.input).toBeUndefined()
    }
    const messages = requests[1]!.body.messages
    expect(messages.slice(2).map((m: Data) => m.role)).toEqual(["assistant", "tool", "tool", "user"])
    expect(messages[2]).toEqual({ role: "assistant", content: "Checking.", tool_calls: [codeA, codeB].map((code, i) => ({
      id: "call_" + i, type: "function", function: { name: "python_repl", arguments: JSON.stringify({ code }) },
    })) })
    expect(messages[3]).toMatchObject({ tool_call_id: "call_0", content: expect.stringContaining("preview") })
    expect(messages[4]).toMatchObject({ tool_call_id: "call_1", content: expect.stringContaining("42") })
    expect(messages[5].content.at(-1)).toEqual({ type: "image_url", image_url: { url: "data:image/png;base64," + png } })
    const payloads = (type: string) => events.filter(e => e.type === type).map(e => e.payload)
    expect(payloads("llm.reasoning_delta").map(p => p.delta)).toEqual(["think", "next"])
    expect(payloads("llm.text_delta").map(p => p.delta)).toEqual(["Checking.", "All ", "done."])
    expect(payloads("llm.usage")[0]).toMatchObject({ input_tokens: 82, output_tokens: 15, cache_read_tokens: 6, cache_creation_tokens: 2, service_tier: "priority" })
    expect(payloads("llm.usage")[1]).toMatchObject({ input_tokens: 90, output_tokens: 5, cache_read_tokens: 7 })
    await restart()
    const next = await turn("format", { output_schema: schema })
    expect(next.filter(e => e.type === "error")).toEqual([])
    expect(next.findLast(e => e.type === "llm.text_done")?.payload.text).toBe('{"ok":true}')
    const again = requests[2]!.body
    expect(again.response_format).toEqual({ type: "json_schema", json_schema: { name: "result", strict: true, schema } })
    expect(again.messages.slice(1, 6)).toEqual(messages.slice(1))
    expect(again.messages.slice(-2)).toEqual([{ role: "assistant", content: "All done." }, { role: "user", content: "format" }])
  })
}, 50_000)

test("Chat Completions never executes a truncated or dropped call and retains failed-step usage", async () => {
  const call = chunk({ tool_calls: [{ index: 0, id: "unsafe-partial", type: "function",
    function: { name: "python_repl", arguments: JSON.stringify({ code: "print('discarded')" }) } }] })
  await withChat((_, n) => {
    if (n === 1) return sse([call, chunk({}, "length"), { choices: [], usage: { prompt_tokens: 40, completion_tokens: 6 } }])
    if (n === 2) return sse([call], false)
    if (n === 3) return sse([call, { error: { code: "server_error", message: "provider crashed" } }])
    if (n === 4) return sse([chunk({ content: "partial" }, "content_filter")])
    return sse([chunk({ content: "recovered" })])
  }, async ({ requests, turn }) => {
    for (const [i, error] of ["output token limit", "finish_reason", "provider crashed", "content_filter"].entries()) {
      const events = await turn("attempt " + i)
      expect(events.findLast(e => e.type === "error")?.payload.message).toContain(error)
      expect(events.some(e => e.type === "llm.text_done" || e.type === "ptc.exec_start")).toBe(false)
      expect(requests).toHaveLength(i + 1)
      if (i === 0) expect(events.find(e => e.type === "llm.usage")?.payload).toMatchObject({ input_tokens: 40, output_tokens: 6 })
    }
    const ok = await turn("recover")
    expect(ok.findLast(e => e.type === "llm.text_done")?.payload.text).toBe("recovered")
    expect(JSON.stringify(requests.at(-1)!.body.messages)).not.toContain("unsafe-partial")
  })
}, 35_000)

test("Chat Completions retries transient failures only before a tool and consumes a DONE-only terminator", async () => {
  await withChat((_, i) => {
    if (i === 1) return sse([{ error: { code: "rate_limit_exceeded", message: "slow down" } }])
    if (i === 2) return sse([chunk({ content: "unfinished" })], false)
    return sse([chunk({ content: "complete" })])
  }, async ({ requests, turn }) => {
    const events = await turn("try")
    expect(requests).toHaveLength(3)
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(events.filter(e => e.type === "llm.text_done").map(e => e.payload.text)).toEqual(["complete"])
    expect(requests[0]!.body.messages).toEqual(requests[2]!.body.messages)
  })
}, 30_000)

test("native --provider chat_completions sends a tool-free answer through the selected endpoint", async () => {
  const root = mkdtempSync("/tmp/pylon-chat-cli-")
  const home = join(root, "home"), workspace = join(root, "ws")
  mkdirSync(home)
  mkdirSync(workspace)
  const requests: RequestLog[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      requests.push({ path: new URL(req.url).pathname, headers: req.headers, body: await req.json() as Data })
      return sse([chunk({ content: "chat answer" }, "stop")])
    },
  })
  try {
    const cli = process.env.PYLON_CLI_BINARY ?? resolve(bin, "../pylon-agent")
    const proc = Bun.spawn([cli, "--provider", "chat_completions", "--model", "local-chat", "exec", "--ephemeral", "hello"], {
      env: {
        PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: join(root, "daemon.sock"),
        PYLON_DAEMON_BIN: bin, PYLON_PYTHON_SCRIPT: script, OPENAI_BASE_URL: mock.url.origin + "/v1",
        OPENAI_API_KEY: "fixture-only", PYTHONDONTWRITEBYTECODE: "1",
      },
      cwd: workspace, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 20_000,
    })
    const [exit, stdout, stderr] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
    expect(exit, stderr).toBe(0)
    expect(stdout).toContain("chat answer")
    expect(requests).toHaveLength(1)
    expect(requests[0]!.path).toBe("/v1/chat/completions")
    expect(requests[0]!.headers.get("authorization")).toBe("Bearer fixture-only")
    expect(requests[0]!.body.model).toBe("local-chat")
  } finally {
    await mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 30_000)
