import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const script = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
const session_id = "usage-owner"

test("native usage records charge cached tokens once, retain failed calls and replay historical rates across the RLM tree", async () => {
  const root = mkdtempSync("/tmp/pylon-usage-")
  const home = join(root, "home")
  const workspace = join(root, "workspace")
  const socketPath = join(root, "socket")
  mkdirSync(home)
  mkdirSync(workspace)
  const config = join(home, "config.json")
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as { model: string; messages?: unknown[] }
    const usage = { input_tokens: 12000, input_tokens_details: { cached_tokens: 4000, cache_write_tokens: 7000 }, output_tokens: 100 }
    const events = body.messages ? [
      { type: "message_start", message: { usage: { input_tokens: 100, cache_read_input_tokens: 500,
        cache_creation_input_tokens: 500, cache_creation: { ephemeral_5m_input_tokens: 300, ephemeral_1h_input_tokens: 200 } } } },
      { type: "content_block_start", index: 0, content_block: { type: "text", text: "reviewed" } },
      { type: "content_block_stop", index: 0 },
      { type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 40 } },
      { type: "message_stop" },
    ] : body.model === "cut" ? [
      { type: "response.incomplete", response: { usage, incomplete_details: { reason: "max_output_tokens" } } },
    ] : [
      { type: "response.output_text.delta", delta: "ready" },
      { type: "response.completed", response: { service_tier: "default", usage } },
    ]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  const base_url = mock.url.origin + "/v1"
  const price = { base_url, input: 2, output: 10, cache_read: 0.1, cache_write: 2.5 }
  writeFileSync(config, JSON.stringify({
    provider: "responses", api_key: "fake", model: "primary", service_tier: "priority", base_url,
    model_prices: {
      responses: { primary: price, worker: price, cut: price },
      anthropic: { primary: { input: 3, output: 15, cache_read: 0.3, cache_write: 3.75, cache_write_1h: 6 } },
    },
  }))
  const events: DaemonEnvelope[] = []
  const start = () => Bun.spawn([daemonBin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
    env: { ...process.env, HOME: root, PYLON_HOME: home, OPENAI_API_KEY: "fake", ANTHROPIC_API_KEY: "fake",
      OPENAI_BASE_URL: base_url, ANTHROPIC_BASE_URL: base_url, PYLON_AUTO_COMPACT_TOKENS: "100000" },
    stdout: "ignore", stderr: "inherit",
  })
  const connect = () => new DaemonClient({ socketPath, daemonBin, workspace, homeDir: home, autoSpawn: false, onEvent: e => events.push(e) })
  let daemon = start()
  let client = connect()
  const rpc = async (cmd: string, data: Record<string, unknown>, response: string) => {
    // Reattaching replays earlier turn errors before the current snapshot.
    const done = client.waitForEvent(e => e.type === response || (e.type === "error" && e.seq === 0), 15_000)
    client.send(cmd, data)
    const result = await done
    if (result.type === "error") throw Error(result.payload.message)
    return result.payload
  }
  const prompt = async (text: string, expected = "completed") => {
    const done = client.waitForEvent(e => e.type === "turn.finished", 15_000)
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
    client.submitPrompt(text)
    expect((await done).payload.outcome).toBe(expected)
    await idle
  }
  const inspect = () => rpc("session.inspect", {}, "session.snapshot")
  const tree = () => events.findLast(e => e.type === "rlm.tree_update")!.payload.nodes
  const last = () => events.findLast(e => e.type === "llm.usage")!.payload
  try {
    await client.connect()
    await rpc("session.create", { session_id }, "session.snapshot")
    await prompt("first")
    expect(last()).toMatchObject({ provider: "responses", model: "primary", service_tier: "default", price_source: "custom",
      input_tokens: 12000, output_tokens: 100, cache_read_tokens: 4000, cache_creation_tokens: 7000 })
    expect(last().cost_usd.total).toBeCloseTo(0.0209, 10)
    await prompt('!await rlm.gather([{"name":"priced","task":"work","model":"worker"}])')
    await inspect()
    const child = tree()[0]
    expect(child).toMatchObject({ status: "done", cache_read_tokens: 4000, cache_creation_tokens: 7000 })
    expect(child.billing.by_model[0].model).toBe("worker")
    expect(child.billing.own.known_cost_usd.total).toBeCloseTo(0.0209, 10)
    await rpc("config.set", { model: "cut" }, "config.snapshot")
    await prompt("cut short", "failed")
    expect(last().cost_usd.total).toBeCloseTo(0.0418, 10)
    await rpc("config.set", { model: "gpt-5.5" }, "config.snapshot")
    await prompt("unpriced proxy")
    expect(last().price_source).toBe("unknown_price")
    expect(last().cost_usd == null).toBe(true)
    await rpc("config.set", { provider: "anthropic", model: "primary", base_url, api_key: "fake" }, "config.snapshot")
    await prompt("another provider")
    expect(last()).toMatchObject({ input_tokens: 1100, output_tokens: 40, cache_write_1h_tokens: 200 })
    expect(last().cost_usd.total).toBeCloseTo(0.003375, 10)
    const before = (await inspect()).billing
    expect(before.own).toMatchObject({ requests: 4, input_tokens: 37100, output_tokens: 340, unpriced_requests: 1 })
    expect(before.own.known_cost_usd.total).toBeCloseTo(0.066075, 10)
    expect(before.by_model.map((row: { provider: string; model: string }) => [row.provider, row.model])).toEqual([
      ["responses", "primary"], ["responses", "cut"], ["responses", "gpt-5.5"], ["anthropic", "primary"],
    ])
    client.close()
    daemon.kill()
    await daemon.exited
    const saved = JSON.parse(readFileSync(config, "utf8"))
    expect(saved.model_prices.responses.primary.input).toBe(2)
    saved.model_prices = {}
    writeFileSync(config, JSON.stringify(saved))
    events.length = 0
    daemon = start()
    client = connect()
    await client.connect()
    const restored = await rpc("session.attach", { session_id }, "session.snapshot")
    expect(restored.billing).toEqual(before)
    await inspect()
    expect(tree()[0].billing).toEqual(child.billing)
    await prompt("after rate removal")
    expect((await inspect()).billing.own.unpriced_requests).toBe(2)
  } finally {
    client.close()
    daemon.kill()
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 60_000)
