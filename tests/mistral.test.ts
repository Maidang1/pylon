import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

type Data = Record<string, any>
type RequestLog = { path: string, authorization: string | null, affinity: string | null, body: Data }
const sessionId = "session-42"
const bin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const script = process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py")

const chunk = (delta: Data, finish_reason: string | null = null) => ({ choices: [{ index: 0, delta, finish_reason }] })
const thinking = (...text: string[]) => ({ type: "thinking", thinking: text.map(text => ({ type: "text", text })) })
const part = (text: string) => ({ type: "text", text })
async function capture(req: Request): Promise<RequestLog> {
  return {
    path: new URL(req.url).pathname, authorization: req.headers.get("authorization"),
    affinity: req.headers.get("x-affinity"), body: await req.json() as Data,
  }
}

function stream(events: Data[], done = true) {
  const data = events.map(ev => "data: " + JSON.stringify(ev) + "\n\n").join("") + (done ? "data: [DONE]\n\n" : "")
  return new Response(data, { headers: { "content-type": "text/event-stream" } })
}

async function withMistral(
  respond: (index: number) => Response,
  run: (fixture: {
    requests: RequestLog[],
    readonly client: DaemonClient,
    turn: (text: string, images?: string[]) => Promise<DaemonEnvelope[]>,
    restart: (profile?: string, nextModel?: string) => Promise<void>,
  }) => Promise<void>,
  model = "mistral-small-latest",
) {
  const root = mkdtempSync("/tmp/pylon-mistral-")
  const home = join(root, "home"), workspace = join(root, "ws"), socketPath = join(root, "daemon.sock")
  mkdirSync(home)
  mkdirSync(workspace)
  const requests: RequestLog[] = []
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      requests.push(await capture(req))
      return respond(requests.length)
    },
  })
  const base = server.url.origin
  const provider = "chat_completions"
  writeFileSync(join(home, "config.json"), JSON.stringify({
    provider, base_url: base, api_key: "config-fixture", model, reasoning_effort: "low",
  }))
  function start(profile: string, selectedModel = model) {
    const base_url = profile === "mistral" ? base : base + "/v1"
    const credential = { type: "api_key", provider, model: selectedModel, base_url, grant: { access: "loopback-test" } }
    writeFileSync(join(home, "provider-auth.json"), JSON.stringify({ selected: profile, credentials: { [profile]: credential } }))
    return Bun.spawn([bin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
      env: { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, OPENAI_BASE_URL: base, PYTHONDONTWRITEBYTECODE: "1" },
      stdout: "ignore", stderr: "inherit",
    })
  }
  const events: DaemonEnvelope[] = []
  const client = () => new DaemonClient({ socketPath, workspace, homeDir: home, daemonBin: bin, autoSpawn: false, onEvent: ev => events.push(ev) })
  let daemon = start("mistral"), c = client()
  async function connect(attach: boolean) {
    await c.connect()
    const snapshot = c.waitForEvent(e => e.type === "session.snapshot" && e.session_id === sessionId, 15_000)
    if (attach) c.attachSession(sessionId)
    else c.createSession("Mistral test", sessionId)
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
      get client() { return c },
      async turn(text, images) {
        const before = events.length
        const done = c.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        c.send("prompt.submit", { text, images })
        await done
        return events.slice(before)
      },
      async restart(profile = "mistral", nextModel) {
        await stop()
        daemon = start(profile, nextModel)
        c = client()
        await connect(true)
      },
    })
  } finally {
    await stop()
    await server.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}

test("Mistral streams interleaved tools, keeps native IDs and normalizes imported calls after switching models", async () => {
  const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  const codes = [
    "import base64; display.image(base64.b64decode('" + png + "')); print('preview')",
    "print(6 * 7)",
    "print('fallback')",
  ]
  await withMistral(n => {
    if (n === 1) return stream([
      chunk({ content: [thinking("pri", "vate"), thinking(" plan"), part("Look"), "ing."] }),
      chunk({ content: [thinking("verify"), part("Next.")] }),
      chunk({ tool_calls: [
        { index: 3, id: "null", function: { name: "placeholder", arguments: '{"code":' } },
        { index: 8, function: { arguments: '{"code":"print(999)"}' } },
        { index: 1, id: "abcdefghi", function: { name: "python_repl", arguments: '{"code":"print(' } },
      ] }),
      chunk({ tool_calls: [{ index: 1, function: { arguments: '6 * 7)"}' } }] }),
      chunk({ tool_calls: [
        { index: 3, id: "abc-defghi", function: { name: "python_repl", arguments: JSON.stringify(codes[0]) + "}" } },
        { index: -1, id: "null", function: { name: "python_repl" } },
      ] }),
      chunk({ tool_calls: [{ function: { arguments: { code: codes[2] } } }] }, "tool_calls"),
      { choices: [], usage: { prompt_tokens: 74, completion_tokens: 15, prompt_tokens_details: { cached_tokens: 8 } } },
    ])
    if (n === 2) return stream([chunk({ content: [thinking("final"), "All "] }), chunk({ content: "done." }, "stop")])
    return stream([chunk({ content: "replayed" }, "stop")])
  }, async ({ requests, turn, restart }) => {
    const events = await turn("inspect", ["data:image/png;base64,AAAA"])
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(requests).toHaveLength(2)
    for (const { path, authorization, body } of requests) {
      expect(path).toBe("/v1/chat/completions")
      expect(authorization).toBe("Bearer loopback-test")
      expect(body).toMatchObject({ model: "mistral-small-latest", stream: true, reasoning_effort: "high" })
      for (const key of ["stream_options", "parallel_tool_calls", "prompt_mode", "service_tier"]) expect(body[key]).toBeUndefined()
      expect(body.tools[0]).toMatchObject({ type: "function", function: { name: "python_repl", strict: false } })
      expect(body.messages[1]).toEqual({ role: "user", content: [part("inspect"), { type: "image_url", image_url: "data:image/png;base64,AAAA" }] })
    }
    const deltas = events.filter(e => e.type === "llm.reasoning_delta" || e.type === "llm.text_delta")
    expect(deltas.map(e => e.payload.delta)).toEqual(["private", " plan", "Look", "ing.", "verify", "Next.", "final", "All ", "done."])
    expect(events.filter(e => e.type === "llm.reasoning_done").map(e => e.payload.text)).toEqual(["private planverify", "final"])
    expect(events.find(e => e.type === "llm.usage")?.payload).toMatchObject({ input_tokens: 74, output_tokens: 15, cache_read_tokens: 8 })
    const rows = requests[1]!.body.messages
    expect(rows.slice(2).map((m: Data) => m.role)).toEqual(["assistant", "tool", "tool", "tool"])
    const ids = ["abc-defghi", "abcdefghi", "toolcall0"]
    expect(rows[2]).toEqual({
      role: "assistant", content: [thinking("private plan"), part("Looking."), thinking("verify"), part("Next.")],
      tool_calls: codes.map((code, i) => ({
        type: "function", index: 0, id: ids[i], function: { name: "python_repl", arguments: JSON.stringify({ code }) },
      })),
    })
    for (const [i, expected] of ["preview", "42", "fallback"].entries()) {
      expect(rows[3 + i]).toMatchObject({ name: "python_repl", tool_call_id: ids[i] })
      expect(rows[3 + i].content[0].text).toContain(expected)
    }
    expect(rows[3].content[1]).toEqual({ type: "image_url", image_url: "data:image/png;base64," + png })
    await restart()
    const again = await turn("repeat")
    expect(again.filter(e => e.type === "error" || e.type === "ptc.exec_start")).toEqual([])
    const replay = requests[2]!.body.messages
    expect(replay.slice(1, 6)).toEqual(rows.slice(1))
    expect(replay.slice(6)).toEqual([{ role: "assistant", content: [thinking("final"), part("All done.")] }, { role: "user", content: "repeat" }])
    await restart("mistral", "mistral-medium-3.5")
    const imported = await turn("switch model")
    expect(imported.filter(e => e.type === "error" || e.type === "ptc.exec_start")).toEqual([])
    const target = requests[3]!.body
    expect(requests.map(r => r.affinity)).toEqual([sessionId, sessionId, sessionId, sessionId])
    expect(target.model).toBe("mistral-medium-3.5")
    const normalized = ["abcdefghi", "mlj703uel", "toolcall0"]
    expect(target.messages[2].tool_calls.map((call: Data) => call.id)).toEqual(normalized)
    expect(target.messages.slice(3, 6).map((row: Data) => row.tool_call_id)).toEqual(normalized)
    expect(target.messages[2].content).toEqual([part("Looking.Next.")])
    expect(JSON.stringify(target)).not.toContain("private plan")
  })
}, 50_000)

test("Mistral clears incomplete calls on model_length, error and stream failure", async () => {
  const call = chunk({ content: [thinking("discard this")], tool_calls: [
    { index: 0, id: "discarded", function: { name: "python_repl", arguments: { code: "print('discarded')" } } },
  ] })
  await withMistral(n => {
    if (n === 1) return stream([call, chunk({}, "model_length"), { choices: [], usage: { prompt_tokens: 17, completion_tokens: 3 } }])
    if (n === 2) return stream([call, chunk({}, "error")])
    if (n === 3) return stream([call, { error: { message: "fixture provider failure" } }])
    if (n === 4) return stream([call], false)
    return stream([chunk({ content: ["recovered"] }, "stop")])
  }, async ({ requests, turn }) => {
    for (const [i, reason] of ["output token limit", "finish_reason: error", "fixture provider failure", "finish_reason"].entries()) {
      const events = await turn("try " + i)
      expect(events.findLast(e => e.type === "error")?.payload.message).toContain(reason)
      expect(events.some(e => e.type === "ptc.exec_start" || e.type === "llm.text_done")).toBe(false)
      expect(requests).toHaveLength(i + 1)
      if (i === 0) expect(events.find(e => e.type === "llm.usage")?.payload).toMatchObject({ input_tokens: 17, output_tokens: 3 })
    }
    const ok = await turn("recover")
    expect(ok.findLast(e => e.type === "llm.text_done")?.payload.text).toBe("recovered")
    expect(JSON.stringify(requests.at(-1)!.body.messages)).not.toContain("discard")
  })
}, 35_000)

test("Mistral uses the current session for side questions and compaction", async () => {
  await withMistral(() => stream([chunk({ content: "answer" }, "stop")]), async ({ client, requests, turn }) => {
    await turn("first")
    const answer = client.waitForEvent(e => e.type === "consult.answer")
    client.send("consult.ask", { text: "side question" })
    await answer
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
    client.send("compact.run", { focus: "summarize" })
    await idle
    expect(requests.map(r => r.affinity)).toEqual([sessionId, sessionId, sessionId])
  })
}, 30_000)

test("Mistral affinity, prompt_mode and thinking stay scoped to the selected profile on a shared gateway", async () => {
  await withMistral(n => stream([chunk({ content: n === 1 ? [thinking("private scratch"), part("public answer")] : "next" }, "stop")]),
    async ({ requests, turn, restart }) => {
      expect((await turn("first")).filter(e => e.type === "error")).toEqual([])
      expect(requests[0]!.affinity).toBe(sessionId)
      expect(requests[0]!.body.prompt_mode).toBe("reasoning")
      expect(requests[0]!.body.reasoning_effort).toBeUndefined()
      await restart("regular")
      expect((await turn("second")).filter(e => e.type === "error")).toEqual([])
      expect(requests[1]!.affinity).toBeNull()
      const next = requests[1]!.body
      expect(next.stream_options).toEqual({ include_usage: true })
      expect(next.messages.slice(-2)).toEqual([{ role: "assistant", content: "public answer" }, { role: "user", content: "second" }])
      expect(JSON.stringify(next)).not.toContain("private scratch")
      expect(JSON.stringify(next)).not.toContain("pylon_mistral_content")
    }, "magistral-small-latest")
}, 40_000)

test("native --provider mistral preserves v1 and drops affinity on same-model failover", async () => {
  const root = mkdtempSync("/tmp/pylon-mistral-cli-")
  const home = join(root, "home"), workspace = join(root, "ws")
  mkdirSync(home)
  mkdirSync(workspace)
  const requests: RequestLog[] = []
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      requests.push(await capture(req))
      if (requests.length === 2) return new Response("busy", { status: 503 })
      if (requests.length === 3) return stream([chunk({ content: "backup reply" }, "stop")])
      return stream([chunk({ content: [thinking("internal"), part("profile reply")] }, "stop")])
    },
  })
  const cli = process.env.PYLON_CLI_BINARY ?? resolve(bin, "../pylon-agent")
  const env = {
    PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: join(root, "daemon.sock"),
    PYLON_DAEMON_BIN: bin, PYLON_PYTHON_SCRIPT: script, OPENAI_BASE_URL: server.url.origin + "/fallback", PYTHONDONTWRITEBYTECODE: "1",
  }
  const run = async (args: string[], input?: string) => {
    const proc = Bun.spawn([cli, ...args], { env, cwd: workspace, stdin: input ? new Blob([input]) : "ignore", stdout: "pipe", stderr: "pipe", timeout: 20_000 })
    const [status, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
    expect(status, err).toBe(0)
    expect(out + err).not.toContain("fixture-profile-key")
    return out
  }
  try {
    writeFileSync(join(home, "providers.json"), JSON.stringify({
      mistral: { provider: "chat_completions", base_url: server.url.origin + "/v1/", model: "mistral-small-latest" },
      regular: { provider: "chat_completions", base_url: server.url.origin + "/v1/", model: "mistral-small-latest" },
    }))
    await run(["login", "mistral", "--api-key-stdin"], "fixture-profile-key\n")
    await run(["auth", "use", "config"])
    const out = await run(["--provider", "mistral", "exec", "--ephemeral", "hello"])
    expect(out).toContain("profile reply")
    expect(requests).toHaveLength(1)
    expect(requests[0]).toMatchObject({
      path: "/v1/chat/completions", authorization: "Bearer fixture-profile-key", body: { model: "mistral-small-latest", stream: true },
    })
    expect(requests[0]!.body.stream_options).toBeUndefined()
    expect(requests[0]!.affinity).toBeTruthy()

    await run(["login", "regular", "--api-key-stdin"], "fixture-backup-key\n")
    writeFileSync(join(home, "config.json"), JSON.stringify({
      retry: { failover: { enabled: true, profiles: ["regular"], maxRetries: 0 } },
    }))
    expect(await run(["--provider", "mistral", "exec", "--ephemeral", "again"])).toContain("backup reply")
    expect(requests[1]!.affinity).toBeTruthy()
    expect(requests[2]).toMatchObject({ authorization: "Bearer fixture-backup-key", affinity: null })
  } finally {
    await server.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 35_000)
