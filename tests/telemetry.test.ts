import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
const script = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
const session_id = "private-session-marker"

function fixture() {
  const root = mkdtempSync("/tmp/pylon-reporting-")
  const home = join(root, "home")
  const workspace = join(root, "private-workspace-marker")
  mkdirSync(home)
  mkdirSync(join(workspace, ".pylon"), { recursive: true })
  // Use a fresh environment. Never take a real collector or credential from the test runner.
  const env = { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, LANG: "en_US.UTF-8" }
  const cli = (args: string[], overrides: Record<string, string> = {}, success = true) => {
    const res = Bun.spawnSync([cliBinary, ...args], { cwd: workspace, env: { ...env, ...overrides }, stdout: "pipe", stderr: "pipe" })
    expect(res.exitCode === 0).toBe(success)
    return res.stdout.toString() + res.stderr.toString()
  }
  return { root, home, workspace, env, cli, config: join(home, "config.json"), project: join(workspace, ".pylon/settings.json") }
}

test("native telemetry settings require explicit per-collector consent and never take an endpoint or opt-in from a project", () => {
  const { root, home, config, project, cli } = fixture()
  const endpoint = "http://127.0.0.1:9999/private-path"
  try {
    expect(cli(["--help"])).toContain("telemetry [status|on|off]")
    writeFileSync(project, JSON.stringify({ telemetry: { enabled: true, endpoint } }))
    expect(cli(["telemetry"])).toContain("no collector configured")
    expect(cli(["telemetry", "on"], {}, false)).toContain("No collector configured")
    for (const url of ["http://collector.invalid/", endpoint + "?credential=secret", "https://key@collector.invalid/"]) {
      const result = cli(["telemetry", "on"], { PYLON_TELEMETRY_URL: url }, false)
      expect(result).toContain("Invalid collector")
      expect(result).not.toContain(url)
    }
    const configData = { telemetry: { endpoint, enabled: true }, model: "private-model-marker" }
    writeFileSync(config, JSON.stringify(configData))
    expect(cli(["telemetry", "status"], { PYLON_TELEMETRY: "1" })).toContain("no consent")
    expect(cli(["telemetry", "on"])).toContain("Telemetry is on")
    expect(cli(["telemetry"])).not.toContain("private-path")
    expect(statSync(join(home, "telemetry.consent.json")).mode & 0o777).toBe(0o600)
    expect(cli(["telemetry"], { PYLON_TELEMETRY_URL: endpoint + "-changed" })).toContain("collector changed")
    for (const [key, value] of Object.entries({ DO_NOT_TRACK: "1", PYLON_OFFLINE: "true", PI_OFFLINE: "yes", PYLON_TELEMETRY: "off" })) {
      expect(cli(["telemetry"], { [key]: value })).toContain("off (" + key + ")")
    }
    writeFileSync(project, JSON.stringify({ telemetry: { enabled: false } }))
    expect(cli(["telemetry", "on"], {}, false)).toContain("disabled")
    expect(cli(["telemetry"])).toContain("project opt-out")
    expect(JSON.parse(readFileSync(config, "utf8"))).toEqual(configData)
    writeFileSync(config, "{")
    expect(cli(["telemetry", "off"])).toContain("Telemetry is off")
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})

test("native turn reporting, preview, manual traces and opt-out use only a loopback collector and closed metadata", async () => {
  const { root, home, workspace, env, config, project, cli } = fixture()
  const socketPath = join(root, "socket")
  const hits: { path: string; token: string | null; body: any }[] = []
  let responseStatus = 202
  const collector = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const path = new URL(req.url).pathname
    hits.push({ path, token: req.headers.get("authorization"), body: await req.json() })
    return new Response("private-response-marker", { status: responseStatus, headers: { location: new URL("/redirected", req.url).href } })
  } })
  const started = Promise.withResolvers<void>()
  const release = Promise.withResolvers<void>()
  let hold = false
  const model = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    await req.text()
    if (hold) {
      started.resolve()
      await release.promise
    }
    const events = [
      { type: "response.output_text.delta", delta: "private-reply-marker" },
      { type: "response.completed", response: { usage: { input_tokens: 120, input_tokens_details: { cached_tokens: 30 }, output_tokens: 10 } } },
    ]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  const base_url = model.url.origin + "/v1"
  const settings = {
    provider: "responses", api_key: "private-key-marker", model: "private-model-marker", base_url,
    telemetry: { endpoint: collector.url.origin + "/metrics" }, traces: { endpoint: collector.url.origin + "/trace" },
  }
  writeFileSync(config, JSON.stringify(settings))
  const daemon = Bun.spawn([daemonBin, "--home", home, "--workspace", workspace, "--socket", socketPath, "--python-script", script], {
    env: { ...env, OPENAI_API_KEY: "private-key-marker", OPENAI_BASE_URL: base_url, PYLON_TRACES_TOKEN: "private-bearer-marker" },
    stdout: "ignore", stderr: "inherit",
  })
  const client = new DaemonClient({ socketPath, daemonBin, workspace, homeDir: home, autoSpawn: false })
  const rpc = async (type: string, payload: Record<string, unknown>, event: string) => {
    const ack = client.waitForEvent(e => e.type === event || (e.type === "error" && e.seq === 0), 15_000)
    client.send(type, payload)
    const result = await ack
    if (result.type === "error") throw Error(result.payload.message)
    return result.payload
  }
  const control = (channel: "traces" | "telemetry", action: string) => rpc("telemetry.control", { channel, action }, "telemetry.result")
  const traces = (action: string) => control("traces", action)
  const prompt = async () => {
    const done = client.waitForEvent(e => e.type === "turn.finished", 15_000)
    const idle = client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
    client.submitPrompt("private-prompt-marker")
    expect((await done).payload.outcome).toBe("completed")
    await idle
  }
  const waitHits = async (expected: number) => {
    for (let n = 0; n < 200 && hits.length < expected; n++) await Bun.sleep(20)
    expect(hits).toHaveLength(expected)
  }
  try {
    await client.connect()
    await rpc("session.create", { session_id }, "session.snapshot")
    await prompt()
    expect((await traces("status")).message).toContain("no consent")
    expect((await traces("login")).message).toContain("not been verified")
    expect(statSync(join(home, "traces.credential.json")).mode & 0o777).toBe(0o600)
    expect((await traces("upload")).ok).toBe(false)
    expect((await traces("upload_all")).ok).toBe(false)
    const local = await rpc("session.trace", { session_id }, "session.trace_result")
    expect(JSON.stringify(local)).toContain("private-prompt-marker")
    expect(hits).toHaveLength(0)

    expect(cli(["telemetry", "on"])).toContain("Telemetry is on")
    expect((await control("telemetry", "status")).message).toContain("Telemetry is on")
    await prompt()
    await waitHits(1)
    expect(hits[0]).toMatchObject({ path: "/metrics", token: null, body: {
      kind: "turn", outcome: "completed", input_tokens: 120, cache_read_tokens: 30, output_tokens: 10, model_steps: 1, requests: 1, child: false,
    } })
    expect((await traces("on")).ok).toBe(true)
    await prompt()
    await waitHits(3)
    expect(hits[2]).toMatchObject({ path: "/trace", token: "Bearer private-bearer-marker", body: { kind: "trace", scope: "turn" } })
    expect(hits[2]!.body.steps.filter((s: any) => s.kind === "usage")).toHaveLength(1)
    expect(hits[2]!.body.steps.at(-1)).toMatchObject({ kind: "outcome", outcome: "completed" })
    expect((await traces("upload")).ok).toBe(true)
    expect(hits[3]!.body.scope).toBe("branch")
    expect(hits[3]!.body.steps.filter((s: any) => s.kind === "usage")).toHaveLength(3)
    expect((await traces("upload_all")).message).toContain("Accepted 1, failed 0")
    expect(hits).toHaveLength(5)
    expect(cli(["telemetry"])).toContain("HTTP 202")
    expect((await control("telemetry", "off")).message).toContain("Telemetry is off")

    for (const status of [307, 500]) {
      responseStatus = status
      const failed = await traces("upload")
      expect(failed.ok).toBe(false)
      expect(failed.message).toContain("HTTP " + status)
      expect(failed.message).not.toContain("private-response-marker")
      expect((await traces("status")).message).toContain("failed · HTTP " + status)
    }
    expect(hits).toHaveLength(7)
    responseStatus = 202
    settings.traces.endpoint += "-new"
    writeFileSync(config, JSON.stringify(settings))
    expect((await traces("upload")).ok).toBe(false)
    expect((await traces("status")).message).toContain("collector changed")
    expect((await traces("on")).ok).toBe(true)
    expect((await traces("upload")).ok).toBe(true)
    expect(hits[7]).toMatchObject({ path: "/trace-new", token: null })
    writeFileSync(project, JSON.stringify({ traces: { enabled: false } }))
    await prompt()
    expect((await traces("upload")).ok).toBe(false)
    expect((await traces("status")).message).toContain("project opt-out")
    writeFileSync(project, "{}")

    // A turn that spans off -> on must not be retroactively shared.
    hold = true
    const pending = prompt()
    await started.promise
    expect((await traces("off")).ok).toBe(true)
    expect((await traces("on")).ok).toBe(true)
    release.resolve()
    await pending
    await Bun.sleep(250)
    expect(hits).toHaveLength(8)
    expect((await traces("off")).ok).toBe(true)
    await prompt()
    await Bun.sleep(150)
    expect(hits).toHaveLength(8)
    for (const hit of hits) {
      expect(JSON.stringify(hit.body)).not.toMatch(/private-|127\.0\.0\.1|\/tmp|session_id|api_key|prompt|stdout|secret|https?:/)
      expect(hit.path).not.toBe("/redirected")
    }
    expect(readFileSync(join(home, "traces.last.json"), "utf8")).not.toContain("private-")
  } finally {
    release.resolve()
    client.close()
    daemon.kill()
    await daemon.exited
    model.stop(true)
    collector.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 60_000)
