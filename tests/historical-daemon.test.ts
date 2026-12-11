import { afterAll, beforeAll, expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { execFileSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { createConnection } from "node:net"
import { join, resolve } from "node:path"
import { createInterface } from "node:readline"
import { cliBinary } from "./helpers/cli"

const repo = resolve(import.meta.dir, "..")
// Last revision before review_target and the typed host.call encoder.
const revision = "6a65e387f771fdf782b4edeca7242825a12c4461"
let tree: string

beforeAll(() => {
  try {
    execFileSync("git", ["cat-file", "-e", revision + "^{commit}"], { cwd: repo, stdio: "pipe" })
  } catch (cause) {
    throw new Error(`Historical daemon tests require commit ${revision}. Fetch it with git fetch --no-tags --depth=1 origin ${revision}`, { cause })
  }
  tree = mkdtempSync("/tmp/pylon-history-")
  const tar = join(tree, "sources.tar")
  execFileSync("git", ["archive", "-o", tar, revision, "zig", "python"], { cwd: repo })
  execFileSync("tar", ["xf", tar], { cwd: tree })
  // The historical daemon target is main.zig linked with libc. It needs no OpenTUI.
  execFileSync("zig", ["build-exe", "main.zig", "-lc", "-femit-bin=" + join(tree, "pylond")], { cwd: join(tree, "zig"), timeout: 120_000 })
}, 130_000)

afterAll(() => { if (tree) rmSync(tree, { recursive: true, force: true }) })

type Peer = { ws: string; env: NodeJS.ProcessEnv & { PYLON_SOCK: string } }

async function withDaemon<T>(version: "historical" | "current", endpoint: string, run: (peer: Peer) => Promise<T>) {
  const root = mkdtempSync(join(tree, "run-"))
  const home = join(root, "home")
  const ws = join(root, "ws")
  mkdirSync(home)
  mkdirSync(ws)
  writeFileSync(join(home, "config.json"), JSON.stringify({ model: "compat-fixture", api_key: "fixture", base_url: endpoint }))
  const bin = version === "historical" ? join(tree, "pylond") : join(repo, "zig/zig-out/bin/pylond")
  const worker = join(version === "historical" ? tree : repo, "python/ptc_worker/runtime.py")
  const env = { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: join(root, "sock"), PYLON_PYTHON_SCRIPT: worker }
  const daemon = Bun.spawn([bin, "--home", home, "--socket", env.PYLON_SOCK, "--workspace", ws, "--python-script", worker], {
    cwd: ws, env, stdout: "ignore", stderr: "inherit",
  })
  try {
    const pidFile = env.PYLON_SOCK + ".pid"
    const deadline = Date.now() + 5000
    while (!existsSync(pidFile) && daemon.exitCode === null && Date.now() < deadline) await Bun.sleep(10)
    expect(Number(readFileSync(pidFile, "utf8"))).toBe(daemon.pid)
    const result = await run({ ws, env })
    expect(Number(readFileSync(pidFile, "utf8"))).toBe(daemon.pid)
    return result
  } finally {
    daemon.kill()
    await daemon.exited
  }
}

const restart = "This daemon does not support review targets. Run pylon-agent daemon restart."

test("new CLI and native TUI show the restart prompt on a pre-review_target daemon", async () => {
  const requests: string[] = []
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(req) {
    requests.push(req.url)
    return new Response("Unexpected model request", { status: 400 })
  } })
  try {
    await withDaemon("historical", mock.url.origin, async ({ ws, env }) => {
      const cli = Bun.spawnSync([cliBinary, "review", "--base", "main"], { cwd: ws, env, timeout: 5000 })
      expect(cli.exitCode).toBe(1)
      expect(cli.stderr.toString().trim()).toBe(restart)
      expect(cli.stdout.toString()).toBe("")

      const screen = new Terminal({ cols: 120, rows: 28, allowProposedApi: true })
      const binary = process.env.PYLON_TUI_BIN ?? join(repo, "zig/zig-out/bin/pylon-tui")
      const tui = Bun.spawn([binary], { cwd: ws, env: { ...env, TERM: "xterm-256color" },
        terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(bytes) } },
      })
      const shown = async (text: string) => {
        const deadline = Date.now() + 5000
        let frame: string
        do {
          const buffer = screen.buffer.active
          frame = Array.from({ length: screen.rows }, (_, y) => buffer.getLine(buffer.viewportY + y)?.translateToString(true)).join("\n")
          if (frame.includes(text)) return frame
          await Bun.sleep(15)
        } while (tui.exitCode === null && Date.now() < deadline)
        throw Error(`Waiting for "${text}" in TUI, exit=${tui.exitCode}\n${frame}`)
      }
      try {
        await shown("compat-fixture")
        tui.terminal!.write("\x1b[200~/review --base main\x1b[201~\r")
        await shown(restart)
        // A subsequent session.inspect reply also drains any older MissingText error.
        tui.terminal!.write("\x1b[200~/context\x1b[201~\r")
        expect(await shown(" · prefix: ")).not.toContain("MissingText")
      } finally {
        tui.kill()
        await tui.exited
        tui.terminal!.close()
        screen.dispose()
      }
      expect(requests).toEqual([])
    })
  } finally { mock.stop(true) }
}, 20_000)

const shell = 'printf "雪\\n"\nexit 7'
const cell = [
  "harness.read_memory()",
  `sh.run(${JSON.stringify(shell)})`,
  'sh.run("sleep 5", timeout=1)',
  'fs.read("missing.txt")',
].join("\n")

// Read the live socket. latin1 preserves each byte through line splitting, including UTF-8
// and JSON escapes. Decode a separate copy for assertions, never reserialize the payload.
async function hostCalls({ ws, env }: Peer) {
  const socket = createConnection(env.PYLON_SOCK).setEncoding("latin1")
  socket.setTimeout(12_000, () => socket.destroy(Error("Timed out waiting for host.call turn")))
  const lines = createInterface({ input: socket })
  const send = (type: string, payload: object) => socket.write(JSON.stringify({ type, payload }) + "\n")
  const payloads: Buffer[] = []
  let execId: string | undefined
  try {
    send("workspace.select", { path: ws })
    for await (const line of lines) {
      const { type, payload } = JSON.parse(Buffer.from(line, "latin1").toString("utf8"))
      if (type === "workspace.selected") send("session.create", { session_id: "wire" })
      if (type === "session.snapshot") send("mode.set", { mode: "full_access" })
      if (type === "mode.changed") send("prompt.submit", { text: "run host calls" })
      if (type === "ptc.exec_start") {
        expect(payload.code).toBe(cell)
        execId = payload.id
      }
      if (type === "host.call") {
        expect(execId).toMatch(/^exec-/)
        expect(payload.exec_id).toBe(execId)
        expect(Number.isSafeInteger(payload.duration_ms) && payload.duration_ms >= 0).toBe(true)
        const marker = ',"payload":'
        const start = line.indexOf(marker)
        expect(start).toBeGreaterThan(0)
        const raw = line.slice(start + marker.length, -1)
        // Only the measured time and the timestamp-derived cell ID vary across runs.
        payloads.push(Buffer.from(raw.replace(`"exec_id":"${execId}"`, '"exec_id":"CELL"')
          .replace(/"duration_ms":\d+/, '"duration_ms":0'), "latin1"))
      }
      if (type === "error") throw Error(payload.message)
      if (type === "turn.finished") {
        expect(payload.outcome).toBe("completed")
        return payloads
      }
    }
    throw Error("Daemon disconnected before turn.finished")
  } finally { lines.close(); socket.destroy() }
}

test("no-hook host.call payload bytes match the historical daemon on the wire", async () => {
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as { input: Array<{ type?: string }> }
    const event = body.input.some(i => i.type === "function_call_output")
      ? { type: "response.output_text.delta", delta: "done" }
      : { type: "response.output_item.done", item: { type: "function_call", id: "fc", call_id: "call", name: "python_repl", arguments: JSON.stringify({ code: cell }) } }
    const events = [event, { type: "response.completed", response: {} }]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  try {
    const baseline = await withDaemon("historical", mock.url.origin, hostCalls)
    expect(baseline.map(raw => JSON.parse(raw.toString("utf8")))).toMatchObject([
      { tool: "harness.read_memory", ok: true },
      { tool: "sh.run", summary: shell, ok: true, exit_code: 7 },
      { tool: "sh.run", summary: "sleep 5", ok: true, timed_out: true },
      { tool: "fs.read", summary: "missing.txt", ok: false, error: expect.stringContaining("missing.txt") },
    ])
    expect(await withDaemon("current", mock.url.origin, hostCalls)).toEqual(baseline)
  } finally { mock.stop(true) }
}, 35_000)
