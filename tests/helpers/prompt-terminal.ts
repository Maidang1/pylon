import { Terminal } from "@xterm/headless"
import { mkdirSync, mkdtempSync, rmSync } from "node:fs"
import { createServer, type Socket } from "node:net"
import { join, resolve } from "node:path"

const binary = process.env.PYLON_TUI_BIN ?? resolve(import.meta.dir, "../../zig/zig-out/bin/pylon-tui")
type Payload = Record<string, unknown>

// Delay admission explicitly so that typeahead, cancellation and session switches
// exercise the real event loop with no dependence on model latency.
export async function editor(visual = "", fallback = "", setup?: (root: string) => void, launch?: Payload) {
  const root = mkdtempSync("/tmp/pylon-prompt-")
  const tmp = join(root, "temporary files")
  mkdirSync(tmp)
  setup?.(root)
  const path = join(root, "peer.sock")
  const requests: Array<{ type: string; payload: Payload }> = []
  let peer: Socket
  const server = createServer(socket => {
    peer = socket
    let buffer = ""
    socket.setEncoding("utf8")
    socket.on("data", chunk => {
      const parts = (buffer + chunk).split("\n")
      buffer = parts.pop()!
      for (const line of parts) requests.push(JSON.parse(line))
    })
  })
  await new Promise<void>((done, fail) => server.once("error", fail).listen(path, done))
  const screen = new Terminal({ cols: 106, rows: 32, allowProposedApi: true })
  const frame = () => Array.from({ length: screen.rows }, (_, y) =>
    screen.buffer.active.getLine(screen.buffer.active.viewportY + y)?.translateToString(true)).join("\n")
  let output = ""
  const decoder = new TextDecoder()
  const proc = Bun.spawn([binary], {
    cwd: root, env: {
      PATH: process.env.PATH, TERM: "xterm-256color", HOME: root, PYLON_HOME: root, PYLON_SOCK: path,
      PYLON_PRIVATE_DAEMON: "1", TMPDIR: tmp, VISUAL: visual, EDITOR: fallback,
      PYLON_LAUNCH_OPTIONS: launch && JSON.stringify(launch),
    },
    terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { const text = decoder.decode(bytes, { stream: true }); output += text; screen.write(text) } },
  })
  const tty = proc.terminal!
  const wait = async (ready: () => boolean, label: string) => {
    const start = Date.now()
    while (!ready()) {
      if (proc.exitCode != null || Date.now() - start > 5000) {
        throw Error("Waiting for " + label + ", exit=" + proc.exitCode + "\n" + JSON.stringify(requests) + "\n" + frame())
      }
      await Bun.sleep(10)
    }
  }
  const seen = (text: string, present = true) => wait(() => frame().includes(text) === present, text)
  const count = (type: string) => requests.filter(r => r.type === type).length
  const request = async (type: string, n = 1) => {
    await wait(() => count(type) >= n, type)
    return requests.filter(r => r.type === type)[n - 1]!.payload
  }
  let session = "one"
  const send = (type: string, payload: Payload) => peer.write(JSON.stringify({ type, payload, session_id: session }) + "\n")
  const attach = async (id: string) => {
    session = id
    send("session.attached", { session_id: session })
    send("session.snapshot", { model: "fixture-" + id, busy: false })
    await seen("fixture-" + id)
  }
  const close = async () => {
    if (proc.exitCode == null) proc.kill()
    await proc.exited
    tty.close()
    screen.dispose()
    peer?.destroy()
    await new Promise<void>(done => server.close(() => done()))
    rmSync(root, { recursive: true, force: true })
  }
  try {
    await request("workspace.select")
    send("workspace.selected", {})
    await request("session.create")
    await attach(session)
  } catch (error) {
    await close()
    throw error
  }
  return {
    root, tmp, frame, seen, wait, output: () => output, request, count, send, attach, close,
    key: (keys: string) => tty.write(keys),
    paste: (value: string) => tty.write("\x1b[200~" + value + "\x1b[201~"),
  }
}
