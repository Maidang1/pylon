import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

type Data = Record<string, any>
type Call = { model: string; headers: Headers; body: Data }
const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
const primaryKey = "local-main-fixture"
const images = ["data:image/png;base64," + png]
const sse = (...items: Data[]) => new Response(items.map(item => "data: " + JSON.stringify(item) + "\n\n").join(""), {
  headers: { "content-type": "text/event-stream" },
})

async function fixture(opts: { googleKey?: string; primary?: string; native?: boolean; subagent?: string } = {}) {
  const root = mkdtempSync("/tmp/pylon-route-")
  const home = join(root, "home"), workspace = join(root, "ws"), socketPath = join(root, "d.sock")
  mkdirSync(home)
  mkdirSync(workspace)
  mkdirSync(join(workspace, ".pylon"))
  const calls: Call[] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as Data
    const path = new URL(req.url).pathname
    const model = String(body.model ?? /models\/([^:]+)/.exec(path)?.[1])
    calls.push({ model, headers: req.headers, body })
    if (path.endsWith("/compact")) return new Response("native compact must not run", { status: 400 })
    if (body.contents) {
      const caption = body.contents.at(-1).parts[0].text
      const tool = model === "vision" && body.contents.at(-1).parts.some((p: Data) => p.inlineData) && caption
      const code = caption === "view clip" ? 'print(await attach_video("clip.mp4"))' : "print(6*7)"
      const part = tool ? { functionCall: { name: "python_repl", args: { code } }, thoughtSignature: "c2ln" }
        : { text: body.tools ? "vision answer" : "compact summary from " + model }
      const bad = model === "failed"
      return sse({ candidates: [{ content: { role: "model", parts: [part] }, finishReason: bad ? "SAFETY" : "STOP" }],
        usageMetadata: { promptTokenCount: 8, candidatesTokenCount: 2 } })
    }
    const usage = { input_tokens: body.input.at(-1)?.content === "near limit" ? 32000 : 5, output_tokens: 1 }
    if (body.input.at(-1)?.content === "display a screenshot") {
      const item = { type: "function_call", id: "fc_a", call_id: "shot", name: "python_repl",
        arguments: JSON.stringify({ code: 'display.image("pixel.png")' }) }
      return sse({ type: "response.output_item.done", item }, { type: "response.completed", response: { output: [item], usage } })
    }
    return sse({ type: "response.output_text.delta", delta: body.tools ? "main answer" : "default summary" },
      { type: "response.completed", response: { usage } })
  } })
  const url = mock.url.origin
  const configPath = join(home, "config.json")
  const config = { provider: "responses", api_key: primaryKey, model: opts.primary ?? "plain",
    subagent_model: opts.subagent, base_url: url + "/v1", reasoning_effort: "high", service_tier: "priority",
    model_prices: { google: { vision: { input: 1, output: 2 }, summary: { input: 3, output: 4 }, failed: { input: 3, output: 4 } } },
  }
  writeFileSync(configPath, JSON.stringify(config))
  writeFileSync(join(home, "provider-auth.json"), JSON.stringify({ credentials: {
    localTeam: { provider: "google", type: "api_key", base_url: url + "/team", model: "do-not-select", grant: { access: "team-fixture" } },
  } }), { mode: 0o600 })
  const settings = (value: Data) => writeFileSync(join(home, "settings.json"), JSON.stringify(value))
  writeFileSync(join(workspace, ".pylon/settings.json"), JSON.stringify({ imageModel: "google/untrusted", auxiliaryModel: "google/untrusted" }))
  writeFileSync(join(home, "models.json"), JSON.stringify({ providers: {
    responses: { models: [{ id: "plain", input: ["text"] }, { id: "has-images", input: ["text", "image"] }] },
    google: { baseUrl: "http://127.0.0.1:1/must-ignore", apiKey: "also-ignore", models: [
      { id: "vision", input: ["text", "image"], reasoning: false },
      { id: "summary", input: ["text"], contextWindow: 80000, maxTokens: 1000 },
      { id: "tiny", input: ["text"], contextWindow: 16, maxTokens: 8 },
      { id: "failed", input: ["text", "image"] },
    ] },
  } }))
  const daemonBin = process.env.PYLON_DAEMON_BIN ?? join(dirname(cliBinary), "pylond")
  const script = process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
  const proc = Bun.spawn([daemonBin, "--socket", socketPath, "--home", home, "--workspace", workspace, "--python-script", script], {
    env: { ...process.env, HOME: root, PYLON_HOME: home, PYLON_CONTEXT_WINDOW: "128000", PYLON_MAX_OUTPUT_TOKENS: "4096",
      OPENAI_API_KEY: "", OPENAI_BASE_URL: url + "/v1", ANTHROPIC_API_KEY: "", ANTHROPIC_BASE_URL: url + "/v1",
      GEMINI_API_KEY: opts.googleKey ?? "vision-only", GOOGLE_API_KEY: "", GEMINI_BASE_URL: url + "/v1beta",
      PYLON_AUTO_COMPACT_TOKENS: "31000", PYLON_NATIVE_COMPACT: opts.native ? "1" : "0" }, stderr: "inherit", stdout: "ignore",
  })
  const events: DaemonEnvelope[] = []
  const client = new DaemonClient({ socketPath, homeDir: home, workspace, daemonBin, autoSpawn: false, onEvent: e => events.push(e) })
  async function request(cmd: string, payload: Data, result: string) {
    const pending = client.waitForEvent(e => e.type === result || (e.type === "error" && e.seq === 0), 15_000)
    client.send(cmd, payload)
    const event = await pending
    if (event.type === "error") throw Error(String(event.payload.message))
    return event.payload
  }
  async function action(cmd: string, payload: Data) {
    const start = events.length
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
    client.send(cmd, payload)
    await idle
    return events.slice(start)
  }
  async function close() {
    client.close()
    proc.kill()
    await proc.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
  try {
    await client.connect()
    await request("session.create", { session_id: "route" }, "session.snapshot")
    client.setMode("full_access")
    return { calls, settings, close, workspace, config: () => JSON.parse(readFileSync(configPath, "utf8")),
      inspect: () => request("session.inspect", {}, "session.snapshot"),
      prompt: (text: string, urls?: string[]) => action("prompt.submit", { text, images: urls }),
      compact: () => action("compact.run", { focus: "keep decisions" }),
    }
  } catch (err) {
    await close()
    throw err
  }
}

test("imageModel routes the entire image turn, bills the actual model and restores text-only prompts", async () => {
  const f = await fixture()
  try {
    f.settings({ imageModel: "vision", allowedModels: ["google/vis*"] })
    const events = await f.prompt("look", images)
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(f.calls.map(c => c.model)).toEqual(["vision", "vision"])
    expect(f.calls[0]!.body.contents.at(-1).parts[1]).toEqual({ inlineData: { mimeType: "image/png", data: png } })
    expect(f.calls[1]!.body.contents.at(-1).parts[0].functionResponse.response.output).toContain("42")
    for (const { body, headers } of f.calls) {
      expect(headers.get("x-goog-api-key")).toBe("vision-only")
      expect(headers.get("authorization")).toBeNull()
      expect(body.generationConfig).toBeUndefined()
    }
    const usage = events.filter(e => e.type === "llm.usage").at(-1)!.payload
    expect(usage).toMatchObject({ provider: "google", model: "vision", service_tier: "auto", price_source: "custom" })
    expect(usage.cost_usd.total).toBeCloseTo(0.000012, 10)
    expect(events.filter(e => e.type === "system.notice" && e.payload.text.includes("imageModel"))).toHaveLength(1)
    await f.prompt("next text")
    const next = f.calls[2]!
    expect(next.model).toBe("plain")
    expect(next.headers.get("authorization")).toBe("Bearer " + primaryKey)
    expect(next.headers.get("x-goog-api-key")).toBeNull()
    expect(next.body.service_tier).toBe("priority")
    expect(JSON.stringify(next.body)).not.toContain(png)
    expect(JSON.stringify(next.body)).toContain("Image omitted")
    expect(JSON.stringify(next.body)).not.toContain("thoughtSignature")
    const state = await f.inspect()
    expect(state.model).toBe("plain")
    expect(state.billing.own.requests).toBe(3)
    expect(state.billing.by_model).toContainEqual(expect.objectContaining({ provider: "google", model: "vision", usage: expect.objectContaining({ requests: 2 }) }))
    expect(f.config().model).toBe("plain")
    writeFileSync(join(f.workspace, "pixel.png"), Buffer.from(png, "base64"))
    const shot = await f.prompt("display a screenshot")
    expect(shot.filter(e => e.type === "error")).toEqual([])
    expect(f.calls.slice(3).map(c => c.model)).toEqual(["plain", "vision"])
    expect(f.calls.at(-1)!.body.contents.at(-1).parts[0].functionResponse.parts[0].inlineData.data).toBe(png)
  } finally { await f.close() }
}, 40_000)

test.skipIf(!Bun.which("ffmpeg"))("a routed tool uses the active Gemini media capability for that step only", async () => {
  const f = await fixture()
  try {
    const clip = join(f.workspace, "clip.mp4")
    const generated = Bun.spawnSync(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=red:s=32x24:r=1", "-t", "1", "-c:v", "mpeg4", clip])
    expect(generated.exitCode, generated.stderr.toString()).toBe(0)
    f.settings({ imageModel: "google/vision" })
    const events = await f.prompt("view clip", images)
    expect(events.find(e => e.type === "ptc.exec_end")?.payload).toMatchObject({ ok: true, video_count: 1 })
    expect(f.calls[1]!.body.contents.at(-1).parts[0].inlineData).toEqual({ mimeType: "video/mp4", data: readFileSync(clip).toString("base64") })
    const direct = await f.prompt('!await attach_video("clip.mp4")')
    expect(direct.find(e => e.type === "ptc.exec_end")?.payload.error).toContain("frames=6")
    expect(f.calls).toHaveLength(2)
  } finally { await f.close() }
}, 25_000)

test("auxiliaryModel owns summary requests and usage, skips a second native call and leaves main selection intact", async () => {
  const f = await fixture({ native: true, subagent: "worker" })
  try {
    f.settings({ auxiliaryModel: "google/summary", allowedModels: ["summary"] })
    await f.prompt("original text")
    const events = await f.compact()
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(f.calls.map(c => c.model)).toEqual(["plain", "summary"])
    const helper = f.calls[1]!
    expect(helper.headers.get("x-goog-api-key")).toBe("vision-only")
    expect(helper.body.tools).toBeUndefined()
    expect(helper.body.systemInstruction.parts[0].text).toContain("compress coding-agent")
    expect(helper.body.contents.at(-1).parts[0].text).toBe("keep decisions")
    const state = await f.inspect()
    expect(state.billing.by_model).toContainEqual(expect.objectContaining({ provider: "google", model: "summary", usage: expect.objectContaining({ requests: 1 }) }))
    await f.prompt("continue")
    expect(f.calls[2]!.model).toBe("plain")
    expect(JSON.stringify(f.calls[2]!.body.input)).toContain("compact summary from summary")
    expect(f.config().subagent_model).toBe("worker")
  } finally { await f.close() }
}, 30_000)

test("automatic compaction uses a saved profile without selecting its login or borrowing the foreground key", async () => {
  const f = await fixture({ googleKey: "" })
  try {
    f.settings({ auxiliaryModel: "localTeam/summary", allowedModels: ["localTeam/*"] })
    await f.prompt("near limit")
    const events = await f.prompt("next")
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(f.calls.map(c => c.model)).toEqual(["plain", "summary", "plain"])
    expect(f.calls[1]!.headers.get("x-goog-api-key")).toBe("team-fixture")
    expect(f.calls[1]!.headers.get("authorization")).toBeNull()
    expect(JSON.stringify(f.calls[1]!.body)).toContain("near limit")
    expect(f.calls[2]!.headers.get("authorization")).toBe("Bearer " + primaryKey)
    expect(JSON.stringify(f.calls[2]!.body.input)).toContain("compact summary from summary")
    expect(f.calls[2]!.body.input.at(-1)).toMatchObject({ role: "user", content: "next" })
    expect((await f.inspect()).model).toBe("plain")
  } finally { await f.close() }
}, 30_000)

test("routing ignores workspace selectors, keeps existing helper behavior, and refuses forbidden model switches", async () => {
  const f = await fixture({ subagent: "worker", googleKey: "" })
  try {
    await f.prompt("unconfigured", images)
    await f.compact()
    expect(f.calls.map(c => c.model)).toEqual(["plain", "worker"])
    expect(JSON.stringify(f.calls[0]!.body.input)).toContain(png)
    for (const [selector, allowedModels, reason] of [
      ["google/vision", [], "ModelNotAllowed"],
      ["google/summary", ["*"], "ModelRejectsImages"],
      ["google/vision", ["*"], "MissingModelCredential"],
    ] as const) {
      f.settings({ imageModel: selector, allowedModels })
      const events = await f.prompt("reject", images)
      expect(events.find(e => e.type === "error")?.payload.message).toContain(reason)
    }
    expect(f.calls).toHaveLength(2)
    f.settings({ imageModel: "google/vision", images: { blockImages: true } })
    await f.prompt("images blocked", images)
    expect(f.calls.at(-1)!.model).toBe("plain")
    expect(JSON.stringify(f.calls.at(-1)!.body)).not.toContain(png)
    for (const [selector, allowedModels, reason] of [
      ["google/summary", [], "ModelNotAllowed"],
      ["google/summary", ["*"], "MissingModelCredential"],
    ] as const) {
      f.settings({ auxiliaryModel: selector, allowedModels })
      const events = await f.compact()
      expect(events.some(e => e.type === "system.notice" && e.payload.text.includes(reason))).toBe(true)
      expect(f.calls.at(-1)!.model).toBe("plain")
    }
  } finally { await f.close() }
}, 45_000)

test("native vision wins, undersized summaries fall back, and a billed failed request never tries a second model", async () => {
  const f = await fixture({ primary: "has-images" })
  try {
    f.settings({ imageModel: "google/vision", auxiliaryModel: "google/tiny" })
    await f.prompt("native", images)
    expect(f.calls[0]!.model).toBe("has-images")
    expect(JSON.stringify(f.calls[0]!.body.input)).toContain(png)
    const notices = await f.compact()
    expect(notices.some(e => e.type === "system.notice" && e.payload.text.includes("ContextWindowTooSmall"))).toBe(true)
    expect(f.calls[1]!.model).toBe("has-images")
    f.settings({ auxiliaryModel: "google/failed" })
    const failed = await f.compact()
    expect(failed.find(e => e.type === "error")?.payload.message).toContain("SAFETY")
    expect(f.calls.map(c => c.model)).toEqual(["has-images", "has-images", "failed"])
    const state = await f.inspect()
    expect(state.billing.by_model).toContainEqual(expect.objectContaining({ provider: "google", model: "failed", usage: expect.objectContaining({ requests: 1 }) }))
  } finally { await f.close() }
}, 30_000)
