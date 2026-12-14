import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

type Data = Record<string, any>
type RequestRow = { path: string; auth: string | null; body: Data }
type Fixture = {
  client: DaemonClient
  home: string
  requests: RequestRow[]
  turn: (text: string) => Promise<DaemonEnvelope[]>
  configure: (policy: Data) => void
}
const bin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const script = process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
const model = "fixture-model"
const primary = "/primary/responses"
const backup = "/blue/chat/completions"
const primaryKey = "primary-fixture-only"
const backupKey = "blue-fixture-only"
const policy = { enabled: true, profiles: ["blue"], maxRetries: 1, baseDelayMs: 0 }
const reset = (e: DaemonEnvelope) => e.type === "system.notice" && e.payload.reset_stream === true
const sse = (...events: Data[]) => new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""),
  { headers: { "Content-Type": "text/event-stream" } })
const busy = () => new Response("try later", { status: 503, headers: { "Retry-After": "0" } })
const longQuota = () => new Response("quota", { status: 429, headers: { "Retry-After-Ms": "60001" } })

async function fixture(
  respond: (n: number) => Response,
  run: (f: Fixture) => Promise<void>,
  autoRetry = true,
) {
  const root = mkdtempSync("/tmp/pylon-fo-")
  const home = join(root, "home"), workspace = join(root, "work"), socketPath = join(root, "s")
  mkdirSync(home)
  mkdirSync(workspace)
  const requests: RequestRow[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(request) {
      requests.push({ path: new URL(request.url).pathname, auth: request.headers.get("authorization"), body: await request.json() as Data })
      return respond(requests.length)
    },
  })
  const url = mock.url.origin
  const configure = (failover: Data) => writeFileSync(join(home, "config.json"), JSON.stringify({
    provider: "responses", model, api_key: primaryKey, base_url: url + "/primary", retry: { failover },
  }))
  configure(policy)
  const blue = { type: "api_key", provider: "chat_completions", model, base_url: url + "/blue", grant: { access: backupKey } }
  const authFile = join(home, "provider-auth.json")
  const saved = JSON.stringify({ credentials: {
    blue, alias: { ...blue, base_url: blue.base_url + "/" },
    primaryCopy: { ...blue, provider: "responses", base_url: url + "/primary", grant: { access: primaryKey } },
    wrong: { ...blue, model: "other", base_url: url + "/wrong" },
    unspecified: { ...blue, model: null, base_url: url + "/unspecified" },
    expired: { ...blue, grant: { ...blue.grant, expires: 1 }, base_url: url + "/expired" },
    green: { ...blue, provider: "responses", base_url: url + "/green", grant: { access: "green-fixture-only" } },
  } })
  writeFileSync(authFile, saved, { mode: 0o600 })
  const daemon = Bun.spawn([bin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
    env: { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYTHONDONTWRITEBYTECODE: "1", OPENAI_BASE_URL: url + "/primary" },
    stdout: "ignore", stderr: "inherit",
  })
  const events: DaemonEnvelope[] = []
  const client = new DaemonClient({ homeDir: home, workspace, socketPath, daemonBin: bin, autoSpawn: false, onEvent: e => events.push(e) })
  try {
    await client.connect()
    if (!autoRetry) {
      const ack = client.waitForEvent(e => e.type === "workspace.selected")
      client.send("workspace.select", { path: workspace, launch: { auto_retry: false } })
      await ack
    }
    const snap = client.waitForEvent(e => e.type === "session.snapshot" && e.session_id === "fo", 15_000)
    client.createSession("Failover", "fo")
    await snap
    await run({
      requests, client, home, configure,
      async turn(text) {
        const start = events.length
        const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt(text)
        await idle
        return events.slice(start)
      },
    })
    expect(readFileSync(authFile, "utf8")).toBe(saved)
    expect(JSON.stringify(events)).not.toMatch(/(primary|blue|green)-fixture-only/)
  } finally {
    client.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    await mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}

test("provider failover retries only the current step, rebuilds Chat history and bills the serving endpoints", async () => {
  const tool = { type: "function_call", name: "python_repl", call_id: "once", id: "fc1", arguments: JSON.stringify({ code: "print(42)" }) }
  await fixture(n => {
    if (n === 1) return sse({ type: "response.completed", response: { output: [
      { type: "reasoning", id: "r", encrypted_content: "opaque-primary", summary: [] }, tool,
    ], usage: { input_tokens: 9, output_tokens: 1 } } })
    if (n === 2) return busy()
    if (n === 3) return sse({ type: "response.output_text.delta", delta: "discard me" },
      { type: "response.failed", response: { error: { code: "server_error", message: primaryKey }, usage: { input_tokens: 10, output_tokens: 3 } } })
    if (n === 4) return sse({ choices: [{ delta: { content: "backup answer" }, finish_reason: "stop" }] },
      { choices: [], usage: { prompt_tokens: 12, completion_tokens: 4 } })
    return sse({ type: "response.output_text.delta", delta: "primary restored" }, { type: "response.completed", response: { output: [] } })
  }, async ({ requests, turn }) => {
    const events = await turn("calculate")
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(events.filter(e => e.type === "ptc.exec_start")).toHaveLength(1)
    expect(events.filter(reset)).toHaveLength(2)
    expect(events.filter(reset).at(-1)?.payload.text).toContain("blue")
    expect(events.findLast(e => e.type === "llm.text_done")?.payload.text).toBe("backup answer")
    expect(requests.map(r => r.path)).toEqual([primary, primary, primary, backup])
    expect(requests.map(r => r.auth)).toEqual([primaryKey, primaryKey, primaryKey, backupKey].map(k => "Bearer " + k))
    expect(requests[2]!.body).toEqual(requests[1]!.body)
    const body = requests[3]!.body
    expect(body.model).toBe(model)
    expect(body.messages.at(-1)).toMatchObject({ role: "tool", tool_call_id: "once", content: expect.stringContaining("42") })
    expect(JSON.stringify(body)).not.toMatch(/opaque-primary|discard me|fixture-only/)
    const usage = events.filter(e => e.type === "llm.usage").map(e => e.payload)
    expect(usage.map(r => [r.provider, r.input_tokens, r.output_tokens])).toEqual([
      ["responses", 9, 1], ["responses", 10, 3], ["chat_completions", 12, 4],
    ])
    expect(usage.at(-1)).toMatchObject({ total_input_tokens: 31, total_output_tokens: 8 })
    expect((await turn("next")).findLast(e => e.type === "llm.text_done")?.payload.text).toBe("primary restored")
    expect(requests.at(-1)?.path).toBe(primary)
    expect(JSON.stringify(requests.at(-1)!.body.input)).toContain("backup answer")
  })
}, 45_000)

test("long HTTP 429 switches immediately, skipping duplicate routes and unavailable or different models", async () => {
  await fixture(n => n === 1 ? longQuota() : n === 2 ? new Response("route unavailable", { status: 404 }) : new Response("Unauthorized green-fixture-only", { status: 401 }),
    async ({ configure, requests, turn }) => {
      configure({ enabled: true, maxRetries: 0, profiles: [
        "primaryCopy", "none-saved", "wrong", "unspecified", "expired", "blue", "blue", "alias", "green",
      ] })
      const events = await turn("quota")
      expect(events.filter(e => e.type === "error").at(-1)?.payload.message).toContain("HTTP 401")
      expect(requests.map(r => r.path)).toEqual([primary, backup, "/green/responses"])
      expect(events.filter(reset)).toHaveLength(2)
      expect(requests.at(-1)?.auth).toBe("Bearer green-fixture-only")
    })
}, 30_000)

test("only the last long HTTP 429 parks one quota wake and retains the backup's reported usage", async () => {
  await fixture(n => n === 1 ? longQuota() : new Response(JSON.stringify({
    error: { message: "busy" }, usage: { prompt_tokens: 17, completion_tokens: 0 },
  }), { status: 429, headers: { "Retry-After": "12.5" } }), async ({ requests, turn, home }) => {
    const events = await turn("park the last reset")
    expect(requests.map(r => r.path)).toEqual([primary, backup])
    expect(events.filter(reset)).toHaveLength(1)
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(events.filter(e => e.type === "llm.usage").map(e => e.payload)).toMatchObject([
      { provider: "chat_completions", input_tokens: 17, output_tokens: 0 },
    ])
    const state = JSON.parse(readFileSync(join(home, "session-artifacts", "fo", "long-tasks.json"), "utf8"))
    expect(state.schedules).toMatchObject([{ label: "quota-resume", status: "scheduled" }])
    const job = state.schedules[0]
    // The park policy adds its standard 30s grace period to the final 12.5s reset.
    expect(job.at_ms - job.created_at_ms).toBe(42_500)
    expect(JSON.stringify(state)).not.toContain(backupKey)
  })
}, 30_000)

test("disabled failover and mismatched candidates keep quick retries, partial calls and permanent errors never switch", async () => {
  await fixture(n => {
    if (n <= 6) return busy()
    if (n === 7) return sse({ type: "response.output_item.added", item: { type: "function_call", call_id: "c", name: "python_repl" } },
      { type: "response.failed", response: { error: { code: "server_error", message: "partial call" } } })
    if (n === 8) return new Response("bad request", { status: 400 })
    return new Response("No endpoints found that support tool use.", { status: 404 })
  }, async ({ configure, requests, turn }) => {
    for (const plan of [{ ...policy, enabled: false }, { ...policy, profiles: ["wrong", "unspecified"] }]) {
      configure(plan)
      const events = await turn("busy")
      expect(events.filter(reset)).toHaveLength(2)
      expect(events.findLast(e => e.type === "error")?.payload.message).toContain("HTTP 503")
    }
    configure(policy)
    const interrupted = await turn("partial")
    expect(interrupted.findLast(e => e.type === "error")?.payload.message).toContain("partial call")
    expect(interrupted.some(e => reset(e) || e.type === "ptc.exec_start")).toBe(false)
    expect((await turn("invalid")).findLast(e => e.type === "error")?.payload.message).toContain("HTTP 400")
    expect((await turn("unsupported")).findLast(e => e.type === "error")?.payload.message).toContain("HTTP 404")
    expect(requests.map(r => r.path)).toEqual(Array(9).fill(primary))
  })
}, 40_000)

test("interrupt during backup backoff cancels all further retries", async () => {
  await fixture(n => n < 3 ? busy() : new Response("busy", { status: 503, headers: { "Retry-After": "9" } }),
    async ({ client, requests, turn }) => {
      const waiting = client.waitForEvent(e => reset(e) && String(e.payload.text).includes("9000 ms"), 15_000)
      const done = turn("interrupt")
      await waiting
      client.interruptStream()
      const events = await done
      expect(events.some(e => e.type === "error")).toBe(false)
      expect(requests.map(r => r.path)).toEqual([primary, primary, backup])
    })
}, 30_000)

test("disabling automatic retry suppresses both backup and quota scheduling", async () => {
  await fixture(longQuota, async ({ requests, turn }) => {
    const events = await turn("no retries")
    expect(events.findLast(e => e.type === "error")?.payload.message).toContain("HTTP 429")
    expect(events.findLast(e => e.type === "error")?.payload.message).toContain("retryAfterMs=60001")
    expect(events.filter(reset)).toHaveLength(0)
    expect(requests.map(r => r.path)).toEqual([primary])
  }, false)
}, 30_000)
