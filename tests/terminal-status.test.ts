import { expect, test } from "bun:test"
import { mkdtempSync, rmSync } from "node:fs"
import { createServer, type Socket } from "node:net"
import { join, resolve } from "node:path"

const binary = process.env.PYLON_TUI_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylon-tui")
const QUERY = "\x1b]7501;?\x1b\\"
const REPLY = "\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\"

// The terminal runtime (herdr-core and friends) answers the OSC 7501 query and
// then watches the reports Pylon writes as the turn and approval state moves.
test("TUI reports program status through OSC 7501", async () => {
  const root = mkdtempSync("/tmp/pylon-status-")
  const path = join(root, "peer.sock")
  const received: Array<{ type: string; payload: Record<string, unknown> }> = []
  let peer: Socket | undefined
  const server = createServer(socket => {
    peer = socket
    socket.setEncoding("utf8")
    let rest = ""
    socket.on("data", chunk => {
      rest += chunk
      const lines = rest.split("\n")
      rest = lines.pop()!
      for (const line of lines) received.push(JSON.parse(line))
    })
  })
  await new Promise<void>((ready, reject) => server.once("error", reject).listen(path, ready))
  const send = (type: string, payload: Record<string, unknown>, session_id = "s") =>
    peer!.write(JSON.stringify({ type, session_id, payload }) + "\n")

  const decoder = new TextDecoder()
  let output = ""
  const proc = Bun.spawn([binary], {
    cwd: root,
    env: {
      PATH: process.env.PATH, TERM: "xterm-256color", HOME: root, PYLON_HOME: root, PYLON_SOCK: path,
      PYLON_PRIVATE_DAEMON: "1", PYLON_DAEMON_BIN: "/usr/bin/false",
    },
    terminal: { cols: 100, rows: 30, data(_tty, bytes) { output += decoder.decode(bytes, { stream: true }) } },
  })
  const tty = proc.terminal!
  const wait = async (condition: () => boolean, label: string) => {
    const start = Date.now()
    while (!condition()) {
      if (proc.exitCode != null || Date.now() - start > 5000) {
        throw Error(`Waiting for ${label}, exit=${proc.exitCode}\n${JSON.stringify(received)}\n${JSON.stringify(output.slice(-2000))}`)
      }
      await Bun.sleep(10)
    }
  }
  const request = async (type: string) => {
    await wait(() => received.some(r => r.type === type), type)
  }
  const occurrences = (text: string) => output.split(text).length - 1
  const reported = async (report: string, n = 1) => {
    await wait(() => occurrences(report) >= n, `${JSON.stringify(report)} x${n}`)
  }

  try {
    await request("workspace.select")
    send("workspace.selected", {})
    await request("session.create")
    send("session.attached", { session_id: "s" })
    send("session.snapshot", { busy: false, model: "status-fixture" }, "s")

    // A terminal that does not answer the query gets nothing; once it answers,
    // Pylon sends its current state.
    expect(output).not.toContain("\x1b]7501;state=")
    await wait(() => output.includes(QUERY), "program status query")
    tty.write(REPLY)
    await reported("\x1b]7501;state=idle:app=pylon\x1b\\")

    send("daemon.status", { state: "running" })
    await reported("\x1b]7501;state=working:app=pylon\x1b\\")

    send("approval.request", { call_id: "a1" })
    await reported("\x1b]7501;state=blocked:kind=permission:app=pylon\x1b\\")
    send("approval.resolved", { call_id: "a1" })
    await reported("\x1b]7501;state=working:app=pylon\x1b\\", 2)

    send("question.request", { call_id: "q1", question: "continue?", options: ["yes", "no"] })
    await reported("\x1b]7501;state=blocked:kind=question:app=pylon\x1b\\")
    send("question.resolved", { call_id: "q1" })

    send("turn.finished", { outcome: "completed" })
    send("daemon.status", { state: "idle" })
    await reported("\x1b]7501;state=done:app=pylon\x1b\\")
  } finally {
    if (proc.exitCode == null) proc.kill()
    await proc.exited
    tty.close()
    peer?.destroy()
    await new Promise<void>(done => server.close(() => done()))
    rmSync(root, { recursive: true, force: true })
  }
})
