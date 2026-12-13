import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

type Data = Record<string, any>
const repo = resolve(import.meta.dir, "..")
const sse = (...events: Data[]) => new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""),
  { headers: { "content-type": "text/event-stream" } })
const completed = (...output: Data[]) => ({ type: "response.completed", response: { output } })
const message = (id: string, phase: string, text: string) => ({
  type: "message", role: "assistant", id, phase, content: [{ type: "output_text", text, annotations: [] }],
})
const call = { type: "function_call", name: "python_repl", id: "fc1", call_id: "c1", arguments: JSON.stringify({ code: "print(6*7)" }) }

async function fixture(
  reply: (body: Data, n: number) => Response,
  run: (client: DaemonClient, events: DaemonEnvelope[], requests: Data[]) => Promise<void>,
) {
  const requests: Data[] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as Data
    requests.push(body)
    return reply(body, requests.length)
  } })
  const root = mkdtempSync("/tmp/pylon-provider-")
  const home = join(root, "home"), workspace = join(root, "ws"), socketPath = join(root, "s")
  mkdirSync(home)
  mkdirSync(workspace)
  const base_url = mock.url.origin + "/v1"
  writeFileSync(join(home, "config.json"), JSON.stringify({ provider: "responses", model: "mock", base_url, api_key: "test" }))
  const daemon = Bun.spawn([join(repo, "zig/zig-out/bin/pylond"), "--home", home, "--workspace", workspace,
    "--socket", socketPath, "--python-script", join(repo, "python/ptc_worker/runtime.py")], {
    env: { ...process.env, HOME: root, PYLON_PROVIDER: "responses", ANTHROPIC_BASE_URL: base_url, ANTHROPIC_API_KEY: "test" },
    stderr: "inherit",
  })
  const events: DaemonEnvelope[] = []
  const client = new DaemonClient({ homeDir: home, workspace, socketPath, autoSpawn: false, onEvent: event => events.push(event) })
  try {
    await client.connect()
    const ready = client.waitForEvent(e => e.type === "session.snapshot" && e.session_id === "replay")
    client.createSession("Provider replay", "replay")
    await ready
    client.setMode("full_access")
    await run(client, events, requests)
  } finally {
    client.close()
    daemon.kill()
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}

function prompt(client: DaemonClient, text: string) {
  const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
  client.submitPrompt(text)
  return idle
}
const reset = (e: DaemonEnvelope) => e.type === "system.notice" && e.payload.reset_stream === true

test("Responses replays native output once, retries only the current step and falls back across providers", async () => {
  const first = [
    { type: "reasoning", id: "r", encrypted_content: "opaque-fixture", summary: [] },
    message("m1", "commentary", "Checking."),
    call,
  ]
  const answer = [message("m2", "commentary", "Almost."), message("m3", "final_answer", "Done.")]
  await fixture((body, n) => {
    if (n === 1) return sse(...first.map((item, output_index) => ({ type: "response.output_item.done", output_index, item })), completed(...first))
    if (n === 2) return new Response("busy", { status: 429, headers: { "Retry-After": "0" } })
    if (n === 3) return sse({ type: "response.output_text.delta", delta: "discard me" })
    if (n === 4) return sse(completed(...answer))
    if (body.messages) return sse({ type: "content_block_start", index: 0, content_block: { type: "text", text: "OK" } },
      { type: "content_block_stop", index: 0 }, { type: "message_stop" })
    return sse({ type: "response.output_text.delta", delta: "OK" }, completed())
  }, async (client, events, requests) => {
    await prompt(client, "Calculate")
    expect(events.filter(e => e.type === "error")).toEqual([])
    expect(events.filter(e => e.type === "ptc.exec_start")).toHaveLength(1)
    expect(events.filter(reset)).toHaveLength(2)
    expect(events.filter(e => e.type === "llm.text_done").at(-1)?.payload.text).toBe("Done.")
    expect(requests).toHaveLength(4)
    expect(requests[0]!.store).toBe(false)
    expect(requests[0]!.include).toContain("reasoning.encrypted_content")
    expect(requests[1]!.input.filter((item: Data) => item.role !== "user" && item.role !== "developer")).toEqual([
      ...first, { type: "function_call_output", call_id: "c1", output: expect.stringContaining("42") },
    ])
    expect(requests[2]).toEqual(requests[1])
    expect(requests[3]).toEqual(requests[1])
    await prompt(client, "Next")
    expect(requests[4]!.input.slice(-3, -1)).toEqual(answer)
    expect(JSON.stringify(requests[4]!.input)).not.toMatch(/discard me|pylon_responses_content/)
    const ack = client.waitForEvent(e => e.type === "config.snapshot" && e.payload.provider === "anthropic")
    client.setConfig({ provider: "anthropic" })
    await ack
    await prompt(client, "Continue")
    const messages = JSON.stringify(requests.at(-1)!.messages)
    expect(messages).not.toMatch(/opaque-fixture|pylon_responses_content/)
    expect(messages).toContain("Done.")
    expect(messages).toContain("tool_result")
    expect(events.filter(e => e.type === "error")).toEqual([])
  })
}, 30_000)

test("transient SSE errors exhaust three attempts, permanent errors and interrupted tool streams stop immediately", async () => {
  await fixture((_, n) => {
    if (n <= 3) return sse({ type: "response.failed", response: { error: { code: "server_error", message: "busy " + n } } })
    if (n === 4) return new Response("bad key", { status: 401 })
    return sse({ type: "response.output_item.done", item: call })
  }, async (client, events, requests) => {
    const lastError = () => events.filter(e => e.type === "error").at(-1)?.payload.message
    await prompt(client, "Transient")
    expect(requests).toHaveLength(3)
    expect(lastError()).toContain("busy 3")
    await prompt(client, "Permanent")
    expect(requests).toHaveLength(4)
    expect(lastError()).toContain("HTTP 401")
    await prompt(client, "Incomplete call")
    expect(requests).toHaveLength(5)
    expect(lastError()).toContain("before the response completed")
    expect(events.some(e => e.type === "ptc.exec_start")).toBe(false)
  })
}, 20_000)

test("interrupt cancels Retry-After before a second request", async () => {
  await fixture(() => new Response("busy", { status: 503, headers: { "Retry-After": "9" } }), async (client, events, requests) => {
    const retry = client.waitForEvent(reset)
    const done = prompt(client, "Cancel")
    expect((await retry).payload.text).toContain("9000 ms")
    const start = performance.now()
    client.interruptStream()
    await done
    expect(performance.now() - start).toBeLessThan(3000)
    expect(requests).toHaveLength(1)
    expect(events.some(e => e.type === "error")).toBe(false)
  })
}, 15_000)
