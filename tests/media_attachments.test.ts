import { expect, test } from "bun:test"
import { client as acpClient, ndJsonStream } from "@agentclientprotocol/sdk"
import { Terminal } from "@xterm/headless"
import { spawn } from "node:child_process"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { Readable, Writable } from "node:stream"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
const pngUrl = "data:image/png;base64," + png
const canSample = Boolean(Bun.which("ffmpeg") && Bun.which("ffprobe"))

function recording(workspace: string) {
  const clip = Bun.spawnSync(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=32x24:r=2", "-t", "4", "-c:v", "ffv1", join(workspace, "screen.mkv")])
  expect(clip.exitCode, clip.stderr.toString()).toBe(0)
}

test("ACP sends embedded images to the model and receives Python images only on the opted-in socket", async () => {
  const root = mkdtempSync("/tmp/pylon-media-")
  const ws = join(root, "workspace")
  const home = join(root, "home")
  const sock = join(root, "pylond.sock")
  mkdirSync(ws)
  mkdirSync(home)
  writeFileSync(join(ws, "sample.png"), Buffer.from(png, "base64"))
  const requests: Array<Array<Record<string, unknown>>> = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const { input } = await req.json() as { input: Array<Record<string, unknown>> }
    requests.push(input)
    const call = {
      type: "function_call", id: "fc_image", call_id: "call_image", name: "python_repl",
      arguments: JSON.stringify({ code: 'print(await attach_image("sample.png"))' }),
    }
    const events = requests.length === 1
      ? [{ type: "response.output_item.done", item: call, output_index: 0 }]
      : [{ type: "response.output_text.delta", delta: "received" }]
    return new Response([...events, { type: "response.completed", response: { usage: { input_tokens: 5, output_tokens: 5 } } }]
      .map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  writeFileSync(join(home, "config.json"), JSON.stringify({ provider: "responses", api_key: "mock", model: "fixture", base_url: mock.url.origin + "/v1" }))
  const bin = resolve(import.meta.dir, "../zig/zig-out/bin/pylond")
  const env = { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: sock, PYLON_DAEMON_BIN: bin }
  const daemon = Bun.spawn([bin, "--socket", sock, "--home", home, "--workspace", ws], { env, stdout: "ignore", stderr: "inherit" })
  const ordinary: string[] = []
  const observer = new DaemonClient({ socketPath: sock, workspace: ws, homeDir: home, autoSpawn: false, onEvent: e => ordinary.push(JSON.stringify(e)) })
  const proc = spawn(cliBinary, ["acp"], { env, cwd: ws, stdio: "pipe" })
  const app = acpClient({ name: "media-test" })
  const updates: Array<Record<string, unknown>> = []
  app.onNotification("session/update", ({ params }) => { updates.push(params.update) })
  try {
    await observer.connect()
    await app.connectWith(ndJsonStream(Writable.toWeb(proc.stdin) as WritableStream<Uint8Array>,
      Readable.toWeb(proc.stdout) as unknown as ReadableStream<Uint8Array>), async agent => {
      const settings = await agent.request("initialize", { protocolVersion: 1, clientCapabilities: {} })
      expect(settings.agentCapabilities?.promptCapabilities).toMatchObject({ image: true, embeddedContext: true })
      const { sessionId } = await agent.request("session/new", { cwd: ws, mcpServers: [] })
      const attached = observer.waitForEvent(e => e.type === "session.snapshot")
      observer.send("session.attach", { session_id: sessionId })
      await attached
      await expect(agent.request("session/prompt", { sessionId, prompt: [
        { type: "resource", resource: { uri: "file:///sample.mp4", mimeType: "video/mp4", blob: "AAAA" } },
      ] })).rejects.toMatchObject({ code: -32602, message: expect.stringContaining("sampled frames") })
      expect(requests).toHaveLength(0)
      const end = observer.waitForEvent(e => e.type === "ptc.exec_end")
      const result = await agent.request("session/prompt", { sessionId, prompt: [
        { type: "text", text: "Compare these" },
        { type: "image", data: png, mimeType: "image/png" },
        { type: "resource", resource: { uri: "file:///embedded.png", mimeType: "image/png", blob: png } },
      ] })
      expect(result.stopReason).toBe("end_turn")
      expect((await end).payload.image_count).toBe(1)
      expect(ordinary.join("")).not.toContain(png)
      expect(ordinary.join("")).not.toContain("ptc.images")
      expect(requests[0]!.at(-1)!.content).toEqual([
        { type: "input_text", text: "Compare these\n\nfile:///embedded.png" },
        { type: "input_image", image_url: pngUrl }, { type: "input_image", image_url: pngUrl },
      ])
      const output = requests[1]!.find(item => item.type === "function_call_output")
      expect(output).toMatchObject({ call_id: "call_image", output: [
        { type: "input_text", text: expect.stringContaining("Attached 1 image") },
        { type: "input_image", image_url: pngUrl },
      ] })
      const id = updates.find(u => u.sessionUpdate === "tool_call")?.toolCallId
      expect(typeof id).toBe("string")
      expect(updates.filter(u => u.sessionUpdate === "tool_call_update" && u.content)).toEqual([
        expect.objectContaining({ toolCallId: id, content: [{ type: "content", content: { type: "image", data: png, mimeType: "image/png" } }] }),
      ])
      expect(updates.some(u => u.toolCallId === id && u.status === "completed")).toBe(true)
      const log = readFileSync(join(home, "sessions", sessionId + ".jsonl"), "utf8")
      expect(log).toContain(png)
      expect(log).not.toContain('"event":"ptc.images"')
      const events = log.split("\n").filter(l => l.includes('"event":"ptc.exec_end"'))
      expect(events).toHaveLength(1)
      expect(events[0]).not.toContain(png)
      await agent.request("session/close", { sessionId })
      updates.length = 0
      await agent.request("session/load", { sessionId, cwd: ws, mcpServers: [] })
      expect(updates.some(u => u.toolCallId === id && u.status === "completed")).toBe(true)
      expect(updates.filter(u => u.sessionUpdate === "tool_call_update" && u.content)).toEqual([])
      await agent.request("session/close", { sessionId })
    })
  } finally {
    observer.close()
    proc.kill()
    daemon.kill("SIGKILL")
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
}, 30_000)

test.skipIf(!canSample)("kernel samples local recordings only when explicitly requested", async () => {
  await withSessionDaemon(async f => {
    recording(f.ws)
    await f.snapshot("session.create", { session_id: "sampling" })
    const cell = async (code: string) => {
      const [end] = await Promise.all([f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end"), f.waitForIdle()])
      return end.payload
    }
    const native = await cell("await attach_video('screen.mkv')")
    expect(native.ok).toBe(false)
    expect(native.error).toContain("frames=6")
    const frames = await cell("print(await attach_video('screen.mkv', frames=3))")
    expect(frames.ok, String(frames.error)).toBe(true)
    expect(frames.stdout).toContain("without audio")
    expect(frames.image_count).toBe(3)
    expect(frames.display_images).toBeUndefined()
    expect((await cell("print('next')")).image_count).toBeUndefined()
    expect(f.modelInputs).toHaveLength(0)
  })
}, 30_000)

test("TUI composes clipboard, file and sampled clip attachments in order", async () => {
  await withSessionDaemon(async f => {
    const folder = join(f.ws, "clipboard-tools")
    mkdirSync(folder)
    const image = join(f.ws, "my screenshot.png")
    writeFileSync(image, Buffer.from(png, "base64"))
    // Stub the OS clipboard command, never read the user's pasteboard.
    for (const name of ["osascript", "wl-paste", "xclip"]) {
      const cmd = name === "osascript" ? "echo " + png : 'cat "my screenshot.png"'
      writeFileSync(join(folder, name), "#!/bin/sh\n" + cmd + "\n", { mode: 0o755 })
    }
    if (canSample) recording(f.ws)
    const screen = new Terminal({ cols: 120, rows: 32, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary], {
      cwd: f.ws, env: { ...process.env, PATH: folder + ":" + process.env.PATH, TERM: "xterm-256color",
        HOME: join(f.home, ".."), PYLON_HOME: f.home, PYLON_SOCK: join(f.home, "../daemon.sock"), PYLON_DAEMON_BIN: f.bin },
      terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = proc.terminal!
    async function visible(text: string) {
      const start = Date.now()
      while (true) {
        const buf = screen.buffer.active
        const frame = Array.from({ length: screen.rows }, (_, y) => buf.getLine(buf.viewportY + y)?.translateToString(true)).join("\n")
        if (frame.includes(text)) return
        if (proc.exitCode != null || Date.now() - start > 10000) throw Error("Waiting for " + text + "\n" + frame)
        await Bun.sleep(20)
      }
    }
    const submit = (text: string) => tty.write("\x1b[200~" + text + "\x1b[201~\r")
    try {
      await visible("mock")
      tty.write("\x16")
      await visible("[Image #1")
      submit("/attach-image 'my screenshot.png'")
      await visible("[Image #2")
      submit("/attach-video --native screen.mkv")
      await visible("Native video input is unavailable")
      tty.write("\x15") // Ctrl+U removes the rejected command but keeps both images.
      if (canSample) {
        submit("/attach-video --frames 2 screen.mkv")
        await visible("[Image #4")
        await visible("2 sampled frames")
      }
      expect(f.modelInputs).toHaveLength(0)
      submit("compare images")
      await visible("answer:")
      expect(f.modelInputs[0]!.at(-1)!.content).toEqual([
        { type: "input_text", text: "compare images" },
        { type: "input_image", image_url: pngUrl }, { type: "input_image", image_url: pngUrl },
        ...Array.from({ length: canSample ? 2 : 0 }, () => ({ type: "input_image", image_url: expect.stringMatching(/^data:image\/jpeg;base64,/) })),
      ])
    } finally {
      proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
  })
}, 30_000)
