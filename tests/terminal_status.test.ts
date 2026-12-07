import { expect, test } from "bun:test"
import { PassThrough, Writable } from "node:stream"
import { createTerminalStatusRenderer } from "../src/client/terminal-status"

const query = "\x1b]7501;?\x1b\\"
const report = (state: string) => `\x1b]7501;state=${state}:app=pylon\x1b\\`

// Exercise OpenTUI's actual native startup, incremental input parser and
// ordered terminal output, with test streams in place of the user's terminal.
async function terminal(enabled = true, tty = true) {
  let bytes = ""
  const stdin = Object.assign(new PassThrough(), { isTTY: tty, setRawMode() {} })
  const stdout = Object.assign(new Writable({
    write(chunk, _encoding, next) { bytes += chunk.toString(); next() },
  }), { isTTY: tty, columns: 40, rows: 8 })
  const { renderer, status } = await createTerminalStatusRenderer({
    stdin: stdin as unknown as NodeJS.ReadStream, stdout: stdout as unknown as NodeJS.WriteStream,
    bufferedOutput: "stdout", remote: true, forwardEnvKeys: [], exitSignals: [],
    consoleMode: "disabled", externalOutputMode: "passthrough",
  }, enabled)
  function capturedReports(): string[] {
    return bytes.match(/\x1b\]7501;state=[^\x1b\x07]+(?:\x1b\\|\x07)/g) ?? []
  }
  return {
    renderer, status,
    input: (text: string) => stdin.emit("data", Buffer.from(text)),
    event(type: string, payload: Record<string, unknown>, session_id = "s") {
      status?.onEvent({ type, session_id, payload, seq: 1 })
    },
    async output() { await renderer.nativeScene.driver.idle(); return bytes },
    capturedReports,
    async reports() { await renderer.nativeScene.driver.idle(); return capturedReports() },
    async close() { renderer.destroy(); await renderer.closed },
  }
}

test("OpenTUI probes once, keeps ordinary keys, and flushes only the latest state on a fragmented reply", async () => {
  const t = await terminal()
  try {
    expect((await t.output()).split(query)).toHaveLength(2)
    const keys: string[] = []
    t.renderer.keyInput.on("keypress", key => keys.push(key.sequence))
    t.event("session.attached", {})
    t.event("session.snapshot", { busy: true })
    t.input("x")
    t.input("\x1b]7501;state=done\x1b\\")
    t.input("\x1b]7501;?")
    expect(await t.reports()).toEqual([])
    t.input("\x1b\\")
    expect(t.renderer.capabilities?.program_status).toBe(true)
    expect(keys).toEqual(["x"])
    expect(await t.reports()).toEqual([report("working")])

    t.event("approval.request", {})
    t.event("turn.finished", { outcome: "failed" }, "child")
    t.event("turn.finished", { outcome: "completed" })
    t.event("daemon.status", { state: "running" }) // queued follow-up
    t.event("turn.finished", { outcome: "failed" })
    t.event("daemon.status", { state: "idle" })
    t.event("session.snapshot", { busy: false })
    t.event("daemon.status", { state: "running" })
    t.event("turn.finished", { outcome: "completed" })
    t.event("daemon.status", { state: "idle" })
    t.event("daemon.status", { state: "running" })
    t.event("turn.finished", { outcome: "interrupted" })
    t.event("daemon.status", { state: "idle" })
    expect(await t.reports()).toEqual(["working", "error", "working", "done", "working", "idle"].map(report))
  } finally { await t.close() }
})

test("BEL reply restricts states, replacement records repeat app, exit leaves the record intact", async () => {
  const t = await terminal()
  try {
    t.input("\x1b]7501; ? : states=done : future=1 : states=idle, working\x07")
    t.event("session.attached", {})
    t.event("daemon.status", { state: "running" })
    t.event("turn.finished", { outcome: "completed" })
    t.event("daemon.status", { state: "idle" })
    expect(await t.reports()).toEqual(["idle", "working", "idle"].map(report))
  } finally { await t.close() }
  t.event("daemon.status", { state: "running" })
  expect(t.capturedReports()).toEqual(["idle", "working", "idle"].map(report))
})

test("a pasted reply cannot opt in, and disconnect ignores old session events until reattach", async () => {
  const t = await terminal()
  try {
    t.input("\x1b[200~" + query + "\x1b[201~")
    t.event("session.attached", {})
    t.event("session.snapshot", { busy: true })
    expect(await t.reports()).toEqual([])
    t.input(query)
    t.status?.disconnect()
    t.event("daemon.status", { state: "running" })
    t.event("session.attached", {}, "other")
    t.event("session.snapshot", { busy: true }, "other")
    t.event("daemon.status", { state: "idle" }, "other")
    expect(await t.reports()).toEqual(["working", "idle", "working", "idle"].map(report))
  } finally { await t.close() }
})

test("a terminal with no compatible fallback receives only a listed state", async () => {
  const t = await terminal()
  try {
    t.input("\x1b]7501;?:states=done\x07")
    t.event("session.attached", {})
    t.event("daemon.status", { state: "running" })
    expect(await t.reports()).toEqual([])
    t.event("turn.finished", { outcome: "completed" })
    t.event("daemon.status", { state: "idle" })
    expect(await t.reports()).toEqual([report("done")])
    t.status?.disconnect()
    expect(await t.reports()).toEqual([report("done")])
  } finally { await t.close() }
})

test("an unanswered probe expires and late replies do not enable publication", async () => {
  const t = await terminal()
  try {
    await Bun.sleep(300)
    t.input(query)
    t.event("session.attached", {})
    t.event("daemon.status", { state: "running" })
    expect(await t.reports()).toEqual([])
  } finally { await t.close() }
})

test("disabled reporting and redirected streams leave no Pylon reporter", async () => {
  for (const [enabled, tty] of [[false, true], [true, false]] as const) {
    const t = await terminal(enabled, tty)
    try {
      expect(t.status).toBeUndefined()
      t.input(query)
      expect(await t.reports()).toEqual([])
    } finally { await t.close() }
  }
})
