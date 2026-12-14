import { expect, test } from "bun:test"
import { gzipSync } from "node:zlib"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

const repo = resolve(import.meta.dir, "..")
type Data = Record<string, any>
const start = { type: "message_start", message: { role: "assistant", content: [], usage: {
  input_tokens: 3, cache_read_input_tokens: 4, cache_creation_input_tokens: 2, output_tokens: 1,
} } }
function block(index: number, content_block: Data, ...deltas: Data[]) {
  return [
    { type: "content_block_start", index, content_block },
    ...deltas.map(delta => ({ type: "content_block_delta", index, delta })),
    { type: "content_block_stop", index },
  ]
}
function end(reason: string, count: number) {
  return [
    { type: "message_delta", delta: { stop_reason: reason }, usage: { output_tokens: count } },
    { type: "message_stop" },
  ]
}
function sse(events: Data[]) {
  return new Response(events.map(event => `event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`).join(""),
    { headers: { "content-type": "text/event-stream" } })
}
async function withDaemon(config: Data, env: Record<string, string>, run: (client: DaemonClient, events: DaemonEnvelope[]) => Promise<void>) {
  const root = mkdtempSync("/tmp/pylon-ant-")
  const home = join(root, "home"), ws = join(root, "work"), socket = join(root, "p.sock")
  mkdirSync(home)
  mkdirSync(ws)
  writeFileSync(join(home, "config.json"), JSON.stringify(config))
  const daemon = Bun.spawn([join(repo, "zig/zig-out/bin/pylond"), "--home", home, "--workspace", ws, "--socket", socket,
    "--python-script", join(repo, "python/ptc_worker/runtime.py")], {
    env: { ...process.env, HOME: root, PYLON_PROVIDER: "responses", OPENAI_API_KEY: "fixture-openai",
      ANTHROPIC_BASE_URL: "http://127.0.0.1:1/v1", ANTHROPIC_API_KEY: "", ...env }, stderr: "inherit",
  })
  const events: DaemonEnvelope[] = []
  const client = new DaemonClient({ workspace: ws, homeDir: home, socketPath: socket, autoSpawn: false, onEvent: e => events.push(e) })
  try {
    await client.connect()
    const session = client.waitForEvent(e => e.type === "session.snapshot" && e.session_id === "ant")
    client.createSession("Anthropic mock", "ant")
    await session
    // Fixture-generated tools run simple arithmetic without an approval prompt.
    client.setMode("full_access")
    await run(client, events)
  } finally {
    client.close()
    daemon.kill()
    await daemon.exited
    rmSync(root, { recursive: true, force: true })
  }
}
function idle(client: DaemonClient) {
  return client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
}

test("native Messages authenticates, streams signed thinking and replays tools, images and usage", async () => {
  const requests: Array<{ path: string; headers: Headers; body: Data }> = []
  const tool = (index: number, id: string, code: string) => block(index, { type: "tool_use", id, name: "python_repl", input: {} },
    { type: "input_json_delta", partial_json: '{"code":' }, { type: "input_json_delta", partial_json: JSON.stringify(code) + "}" })
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
    requests.push({ path: new URL(request.url).pathname, headers: request.headers, body: await request.json() as Data })
    if (requests.length === 1) return sse([start,
      ...block(0, { type: "thinking", thinking: "", signature: "" }, { type: "thinking_delta", thinking: "Calculate." },
        { type: "signature_delta", signature: "signed-fixture" }),
      ...block(1, { type: "redacted_thinking", data: "opaque-fixture" }),
      ...block(2, { type: "text", text: "" }, { type: "text_delta", text: "Checking." }),
      ...tool(3, "toolu_a", "print(6*7)"), ...tool(4, "toolu_b", "print(7*7)"), ...end("tool_use", 12)])
    return sse([start, ...block(0, { type: "text", text: "" }, { type: "text_delta", text: "All " },
      { type: "text_delta", text: "done." }), ...end("end_turn", 5)])
  } })
  const endpoint = `${mock.url.origin}/v1`
  try {
    await withDaemon({ provider: "anthropic", model: "test-claude", reasoning_effort: "high" },
      { ANTHROPIC_BASE_URL: endpoint, ANTHROPIC_API_KEY: "fixture-native" }, async (client, events) => {
        const done = idle(client)
        client.submitPrompt("Calculate both", ["data:image/png;base64,AAAA"])
        await done
        expect(events.filter(e => e.type === "error")).toEqual([])
        expect(requests.length).toBe(2)
        for (const { path, headers, body } of requests) {
          expect(path).toBe("/v1/messages")
          expect(headers.get("x-api-key")).toBe("fixture-native")
          expect(headers.get("authorization")).toBeNull()
          expect(headers.get("anthropic-version")).toBe("2023-06-01")
          expect(body.model).toBe("test-claude")
          expect(body.system).toEqual([
            { type: "text", text: expect.stringContaining("python_repl"), cache_control: { type: "ephemeral" } },
          ])
          expect(body.stream).toBe(true)
          expect(body.max_tokens).toBeGreaterThan(0)
          expect(body.thinking).toEqual({ type: "adaptive" })
          expect(body.output_config).toEqual({ effort: "high" })
          expect(body.tools[0]).toMatchObject({
            name: "python_repl",
            input_schema: { required: ["code"] },
            cache_control: { type: "ephemeral" },
          })
        }
        const messages = requests[1]!.body.messages
        expect(messages.map((m: Data) => m.role)).toEqual(["user", "assistant", "user"])
        expect(messages[0].content).toEqual([{ type: "text", text: "Calculate both" },
          { type: "image", source: { type: "base64", media_type: "image/png", data: "AAAA" } }])
        expect(messages[1].content).toEqual([
          { type: "thinking", thinking: "Calculate.", signature: "signed-fixture" },
          { type: "redacted_thinking", data: "opaque-fixture" }, { type: "text", text: "Checking." },
          { type: "tool_use", id: "toolu_a", name: "python_repl", input: { code: "print(6*7)" } },
          { type: "tool_use", id: "toolu_b", name: "python_repl", input: { code: "print(7*7)" } },
        ])
        expect(messages[2].content).toEqual([
          { type: "tool_result", tool_use_id: "toolu_a", content: expect.stringContaining("42") },
          { type: "tool_result", tool_use_id: "toolu_b", content: expect.stringContaining("49"), cache_control: { type: "ephemeral" } },
        ])
        const payloads = (type: string) => events.filter(e => e.type === type).map(e => e.payload)
        expect(payloads("llm.reasoning_delta").map(p => p.delta)).toEqual(["Calculate."])
        expect(payloads("llm.text_delta").map(p => p.delta)).toEqual(["Checking.", "All ", "done."])
        expect(payloads("llm.text_done").at(-1)?.text).toBe("All done.")
        expect(payloads("llm.usage").map(p => [p.input_tokens, p.output_tokens, p.cache_read_tokens, p.cache_creation_tokens])).toEqual([[9, 12, 4, 2], [9, 5, 4, 2]])
      })
  } finally { mock.stop(true) }
}, 25_000)

test("endpoint changes cannot borrow environment credentials, even when providers share a URL", async () => {
  let requests = 0
  const target = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch() { requests++; return new Response(null, { status: 401 }) } })
  const endpoint = `${target.url.origin}/v1`
  try {
    await withDaemon({ provider: "anthropic", base_url: endpoint }, {
      OPENAI_BASE_URL: endpoint, ANTHROPIC_BASE_URL: "http://127.0.0.1:1/v1", ANTHROPIC_API_KEY: "other-endpoint-key",
    }, async (client, events) => {
      const done = idle(client)
      client.submitPrompt("hello")
      await done
      expect(events.find(e => e.type === "error")?.payload.message).toContain("ANTHROPIC_API_KEY")
      expect(requests).toBe(0)
    })
  } finally { target.stop(true) }
})

test("environment-selected Messages rejects incomplete streams and does not forward credentials through redirects", async () => {
  let calls = 0
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(request) {
    calls++
    if (calls === 1) return sse([start, { type: "error", error: { message: "mock overload" } }])
    if (calls === 2) return sse([start, ...block(0, { type: "tool_use", id: "u1", name: "python_repl", input: { code: "print(1)" } })])
    return Response.redirect(new URL("/redirect-target", request.url), 307)
  } })
  try {
    await withDaemon({}, { PYLON_PROVIDER: "anthropic", ANTHROPIC_BASE_URL: `${mock.url.origin}/v1`, ANTHROPIC_API_KEY: "fixture" }, async (client, events) => {
      for (const message of ["mock overload", "message_stop", "HTTP 307"]) {
        const done = idle(client)
        client.submitPrompt("try")
        await done
        expect(events.filter(e => e.type === "error").at(-1)?.payload.message).toContain(message)
      }
      expect(events.some(e => e.type === "ptc.exec_start")).toBe(false)
      expect(calls).toBe(3)
    })
  } finally { mock.stop(true) }
}, 20_000)

test("/provider switches the running dispatcher, persisted settings, model catalog and next model request", async () => {
  const requests: Array<{ path: string; auth: string | null; nativeKey: string | null; version: string | null }> = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(req) {
    const path = new URL(req.url).pathname
    const auth = req.headers.get("authorization")
    const nativeKey = req.headers.get("x-api-key")
    requests.push({ path, auth, nativeKey, version: req.headers.get("anthropic-version") })
    if (path.endsWith("/models")) return Response.json({ data: [{ id: nativeKey ? "native-model" : "responses-model" }] })
    if (path === "/v1/messages") return sse([start, ...block(0, { type: "text", text: "Claude" }), ...end("end_turn", 1)])
    if (path === "/v1/responses") return sse([{ type: "response.output_text.delta", delta: "Responses" }, { type: "response.completed" }])
    return new Response(null, { status: 404 })
  } })
  const base = `${mock.url.origin}/v1`
  try {
    await withDaemon({ provider: "responses", base_url: base, api_key: "saved-responses", model: "initial" },
      { ANTHROPIC_BASE_URL: base, ANTHROPIC_API_KEY: "native-env", ANTHROPIC_MODEL: "native-model",
        OPENAI_BASE_URL: base, OPENAI_API_KEY: "responses-env", OPENAI_MODEL: "responses-model" }, async (client, events) => {
        const settings = () => JSON.parse(readFileSync(join(client.homeDir, "config.json"), "utf8"))
        async function list(provider?: "anthropic" | "responses", base_url?: string) {
          const request_id = crypto.randomUUID()
          const reply = client.waitForEvent(e => e.type === "config.models.result" && e.payload.request_id === request_id)
          client.listModels({ request_id, provider, base_url })
          return (await reply).payload.models
        }
        expect(await list()).toEqual(["responses-model"])
        expect(requests.at(-1)).toMatchObject({ path: "/v1/models", auth: "Bearer saved-responses", nativeKey: null, version: null })
        expect(await list("anthropic")).toEqual(["native-model"])
        expect(requests.at(-1)).toMatchObject({ path: "/v1/models", auth: null, nativeKey: "native-env", version: "2023-06-01" })
        await list("anthropic", `${mock.url.origin}/other`)
        expect(requests.at(-1)).toMatchObject({ path: "/other/models", auth: null, nativeKey: null, version: "2023-06-01" })
        expect(settings().provider).toBe("responses")

        for (const provider of ["anthropic", "responses"] as const) {
          const native = provider === "anthropic"
          const ack = client.waitForEvent(e => e.type === "config.snapshot")
          client.setConfig({ provider }) // The exact payload sent by /provider.
          const model = native ? "native-model" : "responses-model"
          expect((await ack).payload).toMatchObject({ provider, model, base_url: base, has_api_key: true })
          expect(settings()).toMatchObject({ provider, model, base_url: base })
          expect(await list()).toEqual([model])
          const headers = native ? { auth: null, nativeKey: "native-env", version: "2023-06-01" } :
            { auth: "Bearer responses-env", nativeKey: null, version: null }
          expect(requests.at(-1)).toMatchObject({ path: "/v1/models", ...headers })
          const done = idle(client)
          client.submitPrompt("Tell me the provider")
          await done
          expect(events.filter(e => e.type === "llm.text_done").at(-1)?.payload.text).toBe(native ? "Claude" : "Responses")
          expect(requests.at(-1)).toMatchObject({ path: native ? "/v1/messages" : "/v1/responses", ...headers })
        }
        const rejected = client.waitForEvent(e => e.type === "error")
        client.send("config.set", { provider: "typo" })
        expect((await rejected).payload.message).toContain("InvalidProvider")
        expect(settings().provider).toBe("responses")
      })
  } finally { mock.stop(true) }
}, 20_000)

test("Messages web search continues a hosted tool pause and reports sources with a schema-constrained answer", async () => {
  const bodies: Data[] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(request) {
    bodies.push(await request.json() as Data)
    if (bodies.length === 1) return sse([start,
      ...block(0, { type: "server_tool_use", id: "hosted", name: "web_search", input: {} },
        { type: "input_json_delta", partial_json: '{"query":"recent changes"}' }),
      ...end("pause_turn", 1)])
    return sse([start, ...block(0, { type: "text", text: "" },
      { type: "text_delta", text: '{"ok":true}' },
      { type: "citations_delta", citation: { type: "web_search_result_location", url: "https://example.org/changes", title: "Changes" } }),
      ...end("end_turn", 4)])
  } })
  try {
    await withDaemon({ provider: "anthropic", model: "mock" }, {
      ANTHROPIC_BASE_URL: mock.url.origin, ANTHROPIC_API_KEY: "mock",
    }, async (client, events) => {
      const done = idle(client)
      const schema = { type: "object", properties: { ok: { type: "boolean" } }, required: ["ok"], additionalProperties: false }
      client.send("prompt.submit", { text: "Look up current documentation", web_search: true, output_schema: schema })
      await done
      expect(events.filter(e => e.type === "error")).toEqual([])
      expect(bodies).toHaveLength(2)
      expect(bodies[1]!.messages.at(-1)).toMatchObject({ role: "assistant", content: [
        { type: "server_tool_use", name: "web_search", input: { query: "recent changes" } },
      ] })
      expect(bodies[1]!.output_config.format.schema).toEqual(schema)
      expect(events.filter(e => e.type === "search.activity").map(e => e.payload.text)).toEqual(["recent changes", "https://example.org/changes"])
      expect(events.findLast(e => e.type === "llm.text_done")?.payload.text).toBe('{"ok":true}')
    })
  } finally { mock.stop(true) }
}, 15_000)

test("shared model transport decodes compressed SSE and compressed HTTP errors", async () => {
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const { input } = await req.json() as Data
    const headers = { "content-encoding": "gzip", "content-type": "text/event-stream" }
    if (input.at(-1).content === "error") return new Response(gzipSync("compressed rejection"), { headers, status: 400 })
    const stream = sse([{ type: "response.output_text.delta", delta: "compressed answer" }, { type: "response.completed", response: {} }])
    return new Response(gzipSync(await stream.text()), { headers })
  } })
  try {
    await withDaemon({ provider: "responses", base_url: mock.url.origin + "/v1", model: "mock", api_key: "test" }, {}, async (client, events) => {
      const done = idle(client)
      client.submitPrompt("hello")
      await done
      expect(events.find(e => e.type === "llm.text_done")?.payload.text).toBe("compressed answer")
      const failed = client.waitForEvent(e => e.type === "error")
      client.submitPrompt("error")
      expect((await failed).payload.message).toContain("compressed rejection")
    })
  } finally {
    mock.stop(true)
  }
}, 20_000)

test("interrupting an open Messages stream finishes as interrupted without a transport error", async () => {
  const bytes = await sse([start, ...block(0, { type: "text", text: "" }, { type: "text_delta", text: "partial" })]).arrayBuffer()
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    await req.text()
    return new Response(new ReadableStream({ start(controller) { controller.enqueue(new Uint8Array(bytes)) } }),
      { headers: { "content-type": "text/event-stream" } })
  } })
  try {
    await withDaemon({ provider: "anthropic", base_url: mock.url.origin + "/v1", model: "mock", api_key: "test" }, {}, async (client, events) => {
      const started = client.waitForEvent(e => e.type === "llm.text_delta")
      client.submitPrompt("stop this")
      await started
      const done = client.waitForEvent(e => e.type === "turn.finished")
      client.interruptStream()
      expect((await done).payload.outcome).toBe("interrupted")
      expect(events.filter(e => e.type === "error")).toEqual([])
    })
  } finally {
    mock.stop(true)
  }
}, 20_000)

test("display.image reaches Messages in the corresponding tool_result", async () => {
  const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  const code = "import base64; display.image(base64.b64decode('" + png + "')); print('preview')"
  const requests: Data[] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    requests.push(await req.json() as Data)
    if (requests.length === 1) return sse([start,
      ...block(0, { type: "tool_use", id: "inspect", name: "python_repl", input: {} },
        { type: "input_json_delta", partial_json: JSON.stringify({ code }) }), ...end("tool_use", 1)])
    return sse([start, ...block(0, { type: "text", text: "" }, { type: "text_delta", text: "Seen." }), ...end("end_turn", 2)])
  } })
  try {
    await withDaemon({ provider: "anthropic", model: "mock", api_key: "test", base_url: mock.url.origin + "/v1" }, {},
      async (client, events) => {
        const done = idle(client)
        client.submitPrompt("inspect an image")
        await done
        expect(events.filter(e => e.type === "error")).toEqual([])
        expect(requests[1]!.messages.at(-1).content[0]).toMatchObject({
          type: "tool_result", tool_use_id: "inspect", content: [
            { type: "text", text: expect.stringContaining("preview") },
            { type: "image", source: { type: "base64", media_type: "image/png", data: png } },
          ],
        })
      })
  } finally { mock.stop(true) }
}, 25000)
