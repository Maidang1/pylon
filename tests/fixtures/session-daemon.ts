import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { DaemonClient } from "../helpers/daemon-client"
import type { DaemonEnvelope } from "../helpers/protocol"

function sessionDaemon(env: Record<string, string> = {}) {
  const root = mkdtempSync(join(tmpdir(), "pylon-fork-"))
  const home = join(root, "home")
  const ws = join(root, "workspace")
  const sock = join(root, "daemon.sock")
  mkdirSync(home)
  mkdirSync(ws)
  const modelInputs: Array<Array<Record<string, unknown>>> = []
  const mock = Bun.serve({
    port: 0,
    async fetch(req) {
      const { input, tools } = await req.json() as { input: Array<{ role: string; content: string }>; tools?: Array<{ name: string }> }
      modelInputs.push(input)
      const text = tools?.some(t => t.name === "review_search")
        ? JSON.stringify({ summary: "Reviewed patch", findings: [{ priority: "P2", path: "change", line: 1, message: "Example finding" }] })
        : `answer: ${input.at(-1)?.content}`
      const events = [
        { type: "response.output_text.delta", delta: text },
        { type: "response.completed", response: { usage: { input_tokens: 1, output_tokens: 2 } } },
      ]
      return new Response(events.map(ev => `data: ${JSON.stringify(ev)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } })
    },
  })
  writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "test", model: "mock", base_url: `http://127.0.0.1:${mock.port}/v1` }))
  const bin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../../zig/zig-out/bin/pylond")
  const start = () => Bun.spawn([bin, "--socket", sock, "--home", home, "--workspace", ws], { env: { ...process.env, ...env, HOME: root }, stdout: "ignore", stderr: "inherit" })
  const replay: DaemonEnvelope[] = []
  const client = () => new DaemonClient({ socketPath: sock, homeDir: home, workspace: ws, autoSpawn: false, onEvent: e => replay.push(e) })
  let daemon = start()
  let c = client()
  const request = async (cmd: string, payload: Record<string, unknown>, type: string, timeoutMs?: number) => {
    const pending = c.waitForEvent(ev => ev.type === type || ev.type === "error", timeoutMs)
    c.send(cmd, payload)
    const ev = await pending
    if (type !== "error" && ev.type === "error") throw Error(String(ev.payload.message))
    return ev
  }
  const prompt = async (text: string) => {
    let answered = false
    const completed = c.waitForEvent(ev => {
      if (ev.type === "llm.text_done" && ev.payload.text === `answer: ${text}`) answered = true
      return answered && ev.type === "daemon.status" && ev.payload.state === "idle"
    })
    await Promise.all([completed, request("prompt.submit", { text }, "turn.accepted")])
  }
  const waitForIdle = (timeoutMs = 5000) => c.waitForEvent(ev => ev.type === "daemon.status" && ev.payload.state === "idle", timeoutMs)
  const undo = async () => {
    await Promise.all([waitForIdle(), request("session.undo", { restore_files: false }, "session.restore_result")])
  }
  const snapshot = (cmd: string, payload: Record<string, unknown> = {}) => request(cmd, payload, "session.snapshot")
  const restart = async (signal: "SIGTERM" | "SIGKILL" = "SIGTERM") => {
    c.close()
    daemon.kill(signal)
    await daemon.exited
    daemon = start()
    replay.length = 0
    c = client()
    await c.connect()
  }
  const dispose = async () => {
    c.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    mock.stop(true)
    rmSync(root, { recursive: true, force: true })
  }
  return { home, ws, bin, modelInputs, replay, request, prompt, snapshot, waitForIdle, undo, restart, connect: () => c.connect(), dispose }
}

export async function withSessionDaemon(run: (f: ReturnType<typeof sessionDaemon>) => Promise<void>, env?: Record<string, string>) {
  const fixture = sessionDaemon(env)
  try {
    await fixture.connect()
    await run(fixture)
  } finally {
    await fixture.dispose()
  }
}
