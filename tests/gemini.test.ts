import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

type Data = Record<string, any>
type RequestLog = { url: URL; headers: Headers; body: Data }
const model = "gemini-3-flash-preview"
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
const image = { inlineData: { mimeType: "image/png", data: png } }
const call = (code: string, id?: string) => ({
  functionCall: { name: "python_repl", args: { code }, ...(id ? { id } : {}) },
})
const candidate = (parts: Data[], finishReason?: string, usageMetadata?: Data) => ({
  modelVersion: "resolved-version-behind-a-model-alias",
  candidates: [{ content: { role: "model", parts }, finishReason }], usageMetadata,
})
const answer = candidate([{ text: "done" }], "STOP")
const sse = (...chunks: Data[]) => new Response(chunks.map(c => "data: " + JSON.stringify(c) + "\n\n").join(""), {
  headers: { "Content-Type": "text/event-stream" },
})

async function fixture(reply: (n: number, body: Data) => Response) {
  const root = mkdtempSync("/tmp/pylon-gem-")
  const ws = join(root, "ws"), home = join(root, "home"), socket = join(root, "d.sock")
  mkdirSync(ws)
  mkdirSync(home)
  const requests: RequestLog[] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as Data
    requests.push({ url: new URL(req.url), headers: req.headers, body })
    return reply(requests.length, body)
  } })
  const base = mock.url.origin + "/v1beta"
  writeFileSync(join(home, "config.json"), JSON.stringify({
    provider: "google", model, base_url: base, api_key: "gemini-fixture", reasoning_effort: "high",
  }))
  const daemonBin = process.env.PYLON_DAEMON_BIN ?? join(dirname(cliBinary), "pylond")
  const script = process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
  const env = { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: socket, PYLON_DAEMON_BIN: daemonBin,
    GOOGLE_API_KEY: "", GEMINI_API_KEY: "", GEMINI_BASE_URL: base, OPENAI_API_KEY: "", ANTHROPIC_API_KEY: "",
    OPENAI_BASE_URL: mock.url.origin + "/v1", ANTHROPIC_BASE_URL: mock.url.origin + "/v1" }
  const events: DaemonEnvelope[] = []
  const start = () => Bun.spawn([daemonBin, "--home", home, "--workspace", ws, "--socket", socket, "--python-script", script],
    { env, stderr: "inherit", stdout: "ignore" })
  const connect = () => new DaemonClient({ workspace: ws, homeDir: home, socketPath: socket, autoSpawn: false, onEvent: e => events.push(e) })
  let daemon = start()
  let client = connect()
  async function request(type: string, payload: Data, event: string) {
    const pending = client.waitForEvent(e => e.type === event || e.type === "error", 10_000)
    client.send(type, payload)
    const response = await pending
    if (response.type !== event) throw Error(String(response.payload.message))
    return response.payload
  }
  async function submit(payload: Data) {
    const index = events.length
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
    await request("prompt.submit", payload, "turn.accepted")
    await idle
    return events.slice(index)
  }
  async function stop() {
    client.close()
    daemon.kill()
    await daemon.exited
  }
  async function restart() {
    await stop()
    daemon = start()
    client = connect()
    await client.connect()
    await request("session.attach", { session_id: "gem" }, "session.snapshot")
  }
  async function dispose() {
    await stop()
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
  try {
    await client.connect()
    await request("workspace.select", { path: ws, tool_images: true }, "workspace.selected")
    await request("session.create", { session_id: "gem", title: "Gemini loopback" }, "session.snapshot")
    client.setMode("full_access")
    return { requests, events, request, submit, restart, dispose, ws, home, base, env }
  } catch (e) {
    await dispose()
    throw e
  }
}

test("Gemini reconstructs signed parts, parallel Python results, tool images and cumulative usage across restart", async () => {
  const signed = [
    { text: "Thinking", thought: true, thoughtSignature: "YWJjZA==" },
    { text: "", thoughtSignature: "c2ln" },
    { text: "Checking", thoughtSignature: "dGV4dA==" },
    { ...call('display.image("pixel.png")\nprint(6*7)'), thoughtSignature: "Y2FsbA==" },
    call("print(7*7)", "real-id"),
  ]
  const f = await fixture(n => n === 1 ? sse(
    candidate(signed.slice(0, 2), undefined, { promptTokenCount: 10, cachedContentTokenCount: 3, thoughtsTokenCount: 4 }),
    candidate(signed.slice(2), "STOP", { promptTokenCount: 10, toolUsePromptTokenCount: 5, candidatesTokenCount: 6 }),
  ) : sse(candidate([{ text: "All " }]), candidate([{ text: "done." }], "STOP"), { usageMetadata: { promptTokenCount: 2, candidatesTokenCount: 0 } }))
  try {
    writeFileSync(join(f.ws, "pixel.png"), Buffer.from(png, "base64"))
    const events = await f.submit({ text: "inspect", images: ["data:image/png;base64," + png] })
    const payloads = (type: string) => events.filter(e => e.type === type).map(e => e.payload)
    expect(payloads("error")).toEqual([])
    expect(f.requests).toHaveLength(2)
    const { headers, body, url } = f.requests[0]!
    expect(url.pathname + url.search).toBe("/v1beta/models/" + model + ":streamGenerateContent?alt=sse")
    expect(headers.get("x-goog-api-key")).toBe("gemini-fixture")
    expect(headers.get("authorization")).toBeNull()
    expect(body.model).toBeUndefined()
    expect(body.stream).toBeUndefined()
    expect(body.systemInstruction.parts[0].text).toContain("python_repl")
    expect(body.tools[0].functionDeclarations[0]).toMatchObject({ name: "python_repl", parametersJsonSchema: { required: ["code"] } })
    expect(body.generationConfig.thinkingConfig).toEqual({ includeThoughts: true, thinkingLevel: "HIGH" })
    expect(body.contents.at(-1)).toEqual({ role: "user", parts: [{ text: "inspect" }, image] })
    const history = f.requests[1]!.body.contents
    expect(history.filter((c: Data) => c.role === "model")).toEqual([{ role: "model", parts: signed }])
    expect(history.at(-1)).toEqual({ role: "user", parts: [
      { functionResponse: { name: "python_repl", response: { output: expect.stringContaining("42") }, parts: [image] } },
      { functionResponse: { name: "python_repl", id: "real-id", response: { output: expect.stringContaining("49") } } },
    ] })
    expect(payloads("llm.reasoning_delta").map(p => p.delta)).toEqual(["Thinking"])
    expect(payloads("llm.text_delta").map(p => p.delta)).toEqual(["Checking", "All ", "done."])
    expect(payloads("llm.text_done").at(-1)?.text).toBe("All done.")
    expect(payloads("llm.usage").map(p => [p.input_tokens, p.output_tokens, p.cache_read_tokens ?? 0])).toEqual([[15, 10, 3], [2, 0, 0]])
    await f.restart()
    await f.submit({ text: "resume" })
    expect(f.requests[2]!.body.contents.filter((c: Data) => c.role === "model")).toEqual([
      { role: "model", parts: signed }, { role: "model", parts: [{ text: "All done." }] },
    ])
    await f.request("config.set", { model: "gemini-2.5-flash" }, "config.snapshot")
    await f.submit({ text: "switch" })
    const switched = f.requests[3]!.body
    expect(JSON.stringify(switched)).not.toContain("thoughtSignature")
    expect(switched.contents.find((c: Data) => c.role === "model").parts).toHaveLength(3)
    expect(switched.generationConfig.thinkingConfig).toEqual({ includeThoughts: true, thinkingBudget: 24576 })
    expect(switched.contents).toContainEqual({ role: "user", parts: [image] })
    await f.request("config.set", { model }, "config.snapshot")
    await f.request("compact.run", {}, "compact.summary")
    const summary = f.requests.at(-1)!.body
    expect(summary.tools).toBeUndefined()
    expect(summary.contents.filter((c: Data) => c.role === "model")[0]).toEqual({ role: "model", parts: signed })
  } finally { await f.dispose() }
}, 40_000)

test("Gemini requests JSON schema and retries only a transient stream with no tool activity", async () => {
  const f = await fixture(n => n === 1 ? sse({ error: { code: 503, status: "UNAVAILABLE", message: "retry fixture" } })
    : sse(candidate([{ text: '{"ok":true}' }], "STOP")))
  try {
    const schema = { type: "object", properties: { ok: { type: "boolean" } }, required: ["ok"] }
    const events = await f.submit({ text: "json", output_schema: schema })
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(f.requests).toHaveLength(2)
    expect(f.requests[0]!.body).toEqual(f.requests[1]!.body)
    expect(f.requests[1]!.body.generationConfig).toMatchObject({ responseMimeType: "application/json", responseJsonSchema: schema })
    expect(events.find(e => e.type === "llm.text_done")?.payload.text).toBe('{"ok":true}')
  } finally { await f.dispose() }
}, 20_000)

test("Gemini never runs partial calls on truncation, safety blocks, malformed calls, errors or incomplete streams", async () => {
  const pending = call("print('MUST_NOT_RUN')")
  const cases = [
    ["MAX_TOKENS", [candidate([pending], "MAX_TOKENS", { promptTokenCount: 3, candidatesTokenCount: 7 })]],
    ["SAFETY", [candidate([pending], "SAFETY")]],
    ["MALFORMED_FUNCTION_CALL", [candidate([], "MALFORMED_FUNCTION_CALL")]],
    ["BLOCKLIST", [{ promptFeedback: { blockReason: "BLOCKLIST" } }]],
    ["backend unavailable", [candidate([pending]), { error: { code: 503, status: "UNAVAILABLE", message: "backend unavailable" } }]],
    ["finishReason", [candidate([pending])]],
    ["MalformedFunctionCall", [candidate([{ functionCall: { name: "python_repl", args: "invalid" } }], "STOP")]],
  ] as const
  const f = await fixture(n => sse(...(cases[n - 1]?.[1] ?? [answer])))
  try {
    for (const [i, [reason]] of cases.entries()) {
      const events = await f.submit({ text: "reject " + i })
      expect(events.find(e => e.type === "error")?.payload.message).toContain(reason)
      expect(f.requests).toHaveLength(i + 1)
      if (i === 0) expect(events.find(e => e.type === "llm.usage")?.payload).toMatchObject({ input_tokens: 3, output_tokens: 7 })
    }
    expect(f.events.filter(e => e.type === "ptc.exec_start")).toEqual([])
    expect(JSON.stringify(f.requests.map(r => r.body.contents))).not.toContain("MUST_NOT_RUN")
  } finally { await f.dispose() }
}, 30_000)

test.skipIf(!Bun.which("ffmpeg"))("Gemini preserves real inline video in both directions and isolates unsupported providers", async () => {
  const f = await fixture((n, request) => request.input ? sse(
    { type: "response.output_text.delta", delta: "switched" }, { type: "response.completed", response: {} },
  ) : n === 1 ? sse(candidate([{
    ...call('display.image("pixel.png")\nprint(await attach_video("clip.mp4"))'), thoughtSignature: "YWJj",
  }], "STOP")) : sse(answer))
  try {
    const clip = join(f.ws, "clip.mp4")
    const generated = Bun.spawnSync(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=32x24:r=2", "-t", "1", "-c:v", "mpeg4", clip])
    expect(generated.exitCode, generated.stderr.toString()).toBe(0)
    writeFileSync(join(f.ws, "pixel.png"), Buffer.from(png, "base64"))
    const data = readFileSync(clip).toString("base64")
    const video = { inlineData: { mimeType: "video/mp4", data } }
    const images = ["data:video/mp4;base64," + data]
    const events = await f.submit({ text: "view clip", images })
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(f.requests[0]!.body.contents.at(-1)).toEqual({ role: "user", parts: [{ text: "view clip" }, video] })
    const history = f.requests[1]!.body.contents
    expect(history.at(-2).parts).toEqual([{ functionResponse: {
      name: "python_repl", response: { output: expect.stringContaining("Attached 1 native video") }, parts: [image],
    } }])
    expect(history.at(-1)).toEqual({ role: "user", parts: [video] })
    expect(events.find(e => e.type === "ptc.exec_end")?.payload).toMatchObject({ image_count: 1, video_count: 1 })
    expect(JSON.stringify(events.filter(e => e.type.startsWith("ptc.")))).not.toContain(data)
    expect(JSON.stringify(events.find(e => e.type === "ptc.images")?.payload)).toContain(png)
    await f.request("config.set", { provider: "responses", model: "text", base_url: f.base, api_key: "local" }, "config.snapshot")
    const rejected = await f.request("prompt.submit", { text: "unavailable", images }, "error")
    expect(rejected.message).toContain("--frames 6")
    const switched = await f.submit({ text: "read prior results" })
    expect(switched.filter(e => e.type === "error")).toEqual([])
    const raw = JSON.stringify(f.requests.at(-1)!.body.input)
    expect(raw).not.toContain("thoughtSignature")
    expect(raw).not.toContain(data)
    expect(raw).toContain("Video omitted")
    expect(raw).toContain(png)
    await f.request("config.set", { provider: "google", model, base_url: f.base, api_key: "local" }, "config.snapshot")
    await f.submit({ text: "resume native" })
    expect(f.requests.at(-1)!.body.contents).toContainEqual({ role: "user", parts: [video] })
  } finally { await f.dispose() }
}, 35_000)
