import { expect, test } from "bun:test"
import { spawn } from "node:child_process"
import { once } from "node:events"
import { mkdtempSync, rmSync } from "node:fs"
import { createServer } from "node:net"
import { join } from "node:path"
import { createInterface } from "node:readline"
import { cliBinary } from "./helpers/cli"

test("the trace viewer reports daemon disconnects and rejects malformed session lists", async () => {
  const root = mkdtempSync("/tmp/pylon-trace-cli-")
  const path = join(root, "d.sock")
  let disconnect = true
  const daemon = createServer(socket => {
    const lines = createInterface({ input: socket })
    lines.on("line", line => {
      switch (JSON.parse(line).type) {
        case "workspace.select":
          socket.write(JSON.stringify({ type: "workspace.selected", seq: 0, payload: { session_trace: true } }) + "\n")
          break
        case "session.list":
          if (disconnect) socket.end()
          else socket.write('{"type":"session.list_result","seq":0,"payload":{}}\n')
          break
      }
    })
  })
  daemon.listen(path)
  await once(daemon, "listening")
  const viewer = spawn(cliBinary, ["trace", "--no-open"], {
    cwd: root, env: { ...process.env, HOME: root, PYLON_HOME: root, PYLON_SOCK: path }, stdio: "pipe", timeout: 10_000,
  })
  const exit = once(viewer, "close")
  const output = createInterface({ input: viewer.stdout })
  try {
    const first = await output[Symbol.asyncIterator]().next()
    const address = String(first.value).match(/http:\/\/127\.0\.0\.1:\d+\//)?.[0]
    expect(address).toBeDefined()
    const endpoint = new URL("api/sessions", address!)
    const failed = await fetch(endpoint)
    expect(failed.status).toBe(502)
    expect(await failed.json()).toEqual({ error: "Daemon disconnected while waiting for a reply" })

    disconnect = false
    const malformed = await fetch(endpoint)
    expect(malformed.status).toBe(502)
    expect(await malformed.json()).toEqual({ error: "Invalid session.list reply from daemon" })
  } finally {
    output.close()
    viewer.kill()
    await exit
    await new Promise<void>(resolve => daemon.close(() => resolve()))
    rmSync(root, { recursive: true, force: true })
  }
}, 15_000)
