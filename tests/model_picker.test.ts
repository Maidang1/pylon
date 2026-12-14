import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { editor } from "./helpers/prompt-terminal"

type App = Awaited<ReturnType<typeof editor>>
const config = { model: "main", provider: "responses", reasoning_effort: "medium", has_api_key: true }
async function catalog(t: App, n = 1, models = ["main", "m-2", "m-10"]) {
  const { request_id } = await t.request("config.models.list", n)
  t.send("config.models.result", { request_id, models, reasoning_levels: { "m-2": [], "m-10": ["low", "high"] } })
}

test("Ctrl+L preserves a prompt, search edits the caret and each model keeps its own effort until Enter", async () => {
  const t = await editor()
  try {
    t.send("config.snapshot", config)
    t.paste("draft")
    t.key("\x0c")
    await catalog(t)
    await t.seen("main · responses · current")
    t.key("\x1b[B")
    await t.seen("Effort: unavailable")
    t.key("\x1b[B")
    await t.seen("Effort: high")
    t.key("\x1b[D\x1b[A\x1b[B")
    await t.seen("Effort: low")
    expect(t.count("config.set")).toBe(0)
    t.key("\r")
    expect(await t.request("config.set")).toEqual({ model: "m-10", reasoning_effort: "low" })
    await t.seen("› draft")
    t.key("\x15")
    t.paste("/model m0")
    t.key("\t")
    await catalog(t, 2)
    await t.seen("Search  m0")
    t.key("\x1b[D1")
    await t.seen("m1▏0")
    await t.seen("m-10 · responses")
    t.key("\x03")
    await t.seen("› /model m0")
    t.key("\t")
    await catalog(t, 3)
    await t.seen("m-10 · responses")
    t.key("\r")
    expect(await t.request("config.set", 2)).toEqual({ model: "m-10", reasoning_effort: "high" })
    await t.seen("Ask Pylon to do anything")
    t.paste("/model my/direct-id")
    t.key("\r")
    expect(await t.request("config.set", 3)).toEqual({ model: "my/direct-id" })
  } finally { await t.close() }
}, 20_000)

test("model cycles wrap, respect the allowlist and ignore stale replies after a session switch", async () => {
  const t = await editor()
  try {
    t.send("config.snapshot", config)
    t.paste("preserved")
    t.key("\x1bm")
    await catalog(t)
    expect(await t.request("config.set")).toEqual({ model: "m-2", reasoning_effort: "default", session_only: true })
    t.send("rpc.flushed", { request_id: "config.save" })
    t.send("config.snapshot", { ...config, model: "m-2", provider_id: "responses", session_only: true })
    await t.seen("Session model · responses/m-2")
    await t.seen("› preserved")
    t.key("\x1bM") // Alt+Shift+M in traditional terminals
    await catalog(t, 2)
    expect(await t.request("config.set", 2)).toEqual({ model: "main", reasoning_effort: "medium", session_only: true })
    t.send("rpc.flushed", { request_id: "config.save" })
    t.send("config.snapshot", { ...config, provider_id: "responses", session_only: true })
    await t.seen("Session model · responses/main")
    t.key("\x1b[109;4u") // Alt+Shift+M via CSI u
    await catalog(t, 3)
    expect(await t.request("config.set", 3)).toMatchObject({ model: "m-10", reasoning_effort: "high" })
    writeFileSync(join(t.root, "settings.json"), JSON.stringify({ allowedModels: ["responses/main"] }))
    t.key("\x1bm")
    await catalog(t, 4)
    await t.seen("blocked by allowedModels")
    t.key("\x1bm")
    await catalog(t, 5, ["main"])
    await t.seen("No other models available")
    t.key("\x1bm")
    await t.request("config.models.list", 6)
    await t.attach("two")
    await catalog(t, 6)
    t.key("\x0c")
    await t.seen("Select model")
    expect(t.count("config.set")).toBe(3)
  } finally { await t.close() }
}, 20_000)

test("model sources stay provider-specific and alternate lookup never forwards a launch key", async () => {
  const t = await editor("", "", root => {
    writeFileSync(join(root, "models.json"), JSON.stringify({ providers: {
      responses: { models: [{ id: "same", name: "Primary" }] },
      team: { models: [{ id: "same", name: "Other", reasoning: false }] },
      unsigned: { models: [{ id: "same" }] },
    } }))
    writeFileSync(join(root, "provider-auth.json"), JSON.stringify({ credentials: {
      team: { type: "api_key", provider: "responses", model: "same", base_url: "http://127.0.0.1:1/v1", grant: { access: "test-only" } },
    } }))
  }, { provider: "responses", api_key: "fake-launch-key" })
  try {
    t.send("config.snapshot", { ...config, model: "same" })
    t.key("\x0c")
    expect(await t.request("config.models.list")).toMatchObject({ provider: "responses", api_key: "fake-launch-key" })
    await catalog(t, 1, ["same"])
    await t.seen("same · Primary · responses · current")
    await t.seen("same · Other · team")
    await t.seen("unsigned · require sign in")
    expect(t.count("config.models.list")).toBe(1)
    t.key("\t\t")
    await t.seen("Source: team")
    expect(t.frame()).not.toContain("same · Primary")
    t.key("\x12")
    const lookup = await t.request("config.models.list", 2)
    expect(lookup).toEqual({ provider: "team", request_id: "2" })
    await catalog(t, 2, ["same", "team-only"])
    await t.seen("team-only")
    await t.seen("Effort: unavailable")
    t.key("\r")
    expect(await t.request("config.set")).toEqual({ provider: "team", model: "same", session_only: true, reasoning_effort: "default" })
    expect(t.output()).not.toContain("test-only")
    expect(t.output()).not.toContain("fake-launch-key")
  } finally { await t.close() }
}, 20_000)

test("picker displays actual prices and keeps the selected model through a reordered refresh", async () => {
  const t = await editor("", "", root => {
    writeFileSync(join(root, "config.json"), JSON.stringify({ model_prices: { responses: {
      main: { input: 0, cache_read: 0.25, output: 2 },
      "m-2": { base_url: "http://127.0.0.1:7", input: 1, output: 3 },
    } } }))
  })
  try {
    t.send("config.snapshot", { ...config, base_url: "http://127.0.0.1:1" })
    t.key("\x0c")
    await catalog(t)
    await t.seen("USD / 1M tokens · input 0 · cached 0.25 · output 2")
    t.key("\x1b[B")
    await t.seen("Price unknown")
    t.key("\x12")
    await catalog(t, 2, ["m-10", "m-2", "main"])
    await t.seen("Effort: unavailable")
    t.key("\r")
    expect(await t.request("config.set")).toMatchObject({ model: "m-2" })
    writeFileSync(join(t.root, "settings.json"), JSON.stringify({ allowedModels: "bad" }))
    t.key("\x1bm")
    await t.seen("Model lookup failed (InvalidAllowedModels)")
    expect(t.count("config.models.list")).toBe(2)
    expect(t.count("config.set")).toBe(1)
  } finally { await t.close() }
}, 20_000)

test("custom model keys work in the prompt and leave modal navigation alone", async () => {
  const t = await editor("", "", root => {
    writeFileSync(join(root, "keybindings.json"), JSON.stringify({
      "app.model.select": "ctrl+y", "app.model.cycleForward": "alt+j", "app.model.cycleBackward": "alt+k",
    }))
  })
  try {
    t.send("config.snapshot", config)
    t.key("\x0c\x19")
    await catalog(t)
    await t.seen("Select model")
    t.key("\x1bj\x1bk\x03")
    await t.seen("Select model", false)
    expect(t.count("config.models.list")).toBe(1)
    t.key("\x1bj")
    await catalog(t, 2)
    expect(await t.request("config.set")).toMatchObject({ model: "m-2" })
    t.key("\x1bk")
    await catalog(t, 3)
    expect(await t.request("config.set", 2)).toMatchObject({ model: "m-10" })
  } finally { await t.close() }
}, 20_000)

test("the next native daemon turn uses the cycled model and clamped effort without changing defaults", async () => {
  const root = mkdtempSync("/tmp/pylon-model-")
  const home = join(root, "home"), ws = join(root, "work"), socket = join(root, "s")
  mkdirSync(home)
  mkdirSync(ws)
  const turns: unknown[] = []
  const requests: Array<[string, string | null]> = []
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const path = new URL(req.url).pathname
    requests.push([path, req.headers.get("Authorization")])
    if (path === "/v1/models") return Response.json({ data: [{ id: "local-main" }, { id: "local-next", reasoning_levels: ["low", "high"] }] })
    if (path === "/team/models") return Response.json({ data: [{ id: "team-text", reasoning: false }] })
    if (path !== "/v1/responses" && path !== "/team/responses") return new Response("unexpected endpoint", { status: 404 })
    turns.push(await req.json())
    const delta = path === "/team/responses" ? "team fixture answered" : "local fixture answered"
    const events = [{ type: "response.output_text.delta", delta }, { type: "response.completed", response: {} }]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  const defaults = JSON.stringify({ model: "local-main", reasoning_effort: "medium", base_url: server.url.origin + "/v1", api_key: "fake" })
  writeFileSync(join(home, "config.json"), defaults)
  writeFileSync(join(home, "provider-auth.json"), JSON.stringify({ credentials: {
    team: { type: "api_key", provider: "responses", model: "team-text", base_url: server.url.origin + "/team", grant: { access: "team-fixture" } },
  } }))
  const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
  const tuiBin = process.env.PYLON_TUI_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylon-tui")
  const script = resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
  const env = { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_SOCK: socket, PYLON_PRIVATE_DAEMON: "1", TERM: "xterm-256color" }
  const daemon = Bun.spawn([daemonBin, "--home", home, "--workspace", ws, "--socket", socket, "--python-script", script],
    { cwd: ws, env, stdout: "ignore", stderr: "inherit" })
  try {
    for (let i = 0; i < 500 && !existsSync(socket) && daemon.exitCode === null; i++) await Bun.sleep(10)
    expect(existsSync(socket)).toBeTrue()
    const screen = new Terminal({ cols: 110, rows: 32, allowProposedApi: true })
    const ui = Bun.spawn([tuiBin], { cwd: ws, env, terminal: {
      cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(bytes) },
    } })
    const tty = ui.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, y) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + y)?.translateToString(true)).join("\n")
    const shown = async (text: string, visible = true) => {
      const end = Date.now() + 6000
      while (frame().includes(text) !== visible) {
        if (ui.exitCode !== null || Date.now() > end) throw Error("Waiting for " + text + "\n" + frame())
        await Bun.sleep(15)
      }
    }
    try {
      await shown("local-main")
      tty.write("\x1bm")
      await shown("Session model · responses/local-next")
      tty.write("test the new model\r")
      await shown("local fixture answered")
      await shown("esc to interrupt", false)
      expect(turns).toHaveLength(1)
      expect(turns[0]).toMatchObject({ model: "local-next", reasoning: { effort: "high" } })
      tty.write("\x0c")
      await shown("local-next · responses · current")
      tty.write("\t\t")
      await shown("Source: team")
      expect(requests.some(([path]) => path.startsWith("/team/"))).toBeFalse()
      tty.write("\x12")
      await shown("team-text · team")
      tty.write("\r")
      await shown("Session model · team/team-text")
      tty.write("try the other source\r")
      await shown("team fixture answered")
      expect(turns[1]).toMatchObject({ model: "team-text" })
      expect(turns[1]).not.toHaveProperty("reasoning")
      expect(requests.filter(([path]) => path.startsWith("/team/"))).toEqual([
        ["/team/models", "Bearer team-fixture"], ["/team/responses", "Bearer team-fixture"],
      ])
      expect(readFileSync(join(home, "config.json"), "utf8")).toBe(defaults)
    } finally {
      ui.kill()
      await ui.exited
      tty.close()
      screen.dispose()
    }
  } finally {
    daemon.kill()
    await daemon.exited
    server.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 30_000)

test("the active device URL alone goes to OSC 52, with printable input and cancellation preserved", async () => {
  let verification = ""
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(req) {
    if (new URL(req.url).pathname === "/device") return Response.json({
      device_code: "private-device-code", user_code: "TEST-123", verification_uri_complete: verification, expires_in: 60, interval: 20,
    })
    return Response.json({ error: "authorization_pending" }, { status: 400 })
  } })
  const origin = server.url.origin
  verification = origin + "/verify?example=one&next=two"
  const t = await editor()
  try {
    writeFileSync(join(t.root, "providers.json"), JSON.stringify({ demo: {
      provider: "responses", base_url: origin + "/v1", client_id: "local",
      device_authorization_endpoint: origin + "/device", token_endpoint: origin + "/token",
    } }))
    t.paste("/login demo device")
    t.key("\r")
    await t.seen("TEST-123")
    await t.seen("copy login URL")
    const encoded = Buffer.from(verification).toString("base64")
    const copies = () => t.output().split(encoded).length - 1
    expect(copies()).toBe(0)
    t.key("c")
    await t.seen("Copied to the terminal clipboard")
    expect(copies()).toBe(1)
    t.key("abc")
    await t.seen("› abc")
    t.key("\x1bc")
    await t.wait(() => copies() === 2, "second OSC 52 copy")
    t.key("\x15\x1b")
    await t.seen("Provider login cancelled")
    t.key("c")
    await t.seen("› c")
    expect(copies()).toBe(2)
    expect(t.output()).not.toContain("private-device-code")
    expect(t.count("prompt.submit")).toBe(0)
  } finally {
    server.stop(true)
    await t.close()
  }
}, 20_000)
