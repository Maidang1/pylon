import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { dirname, join, resolve } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

const socket = (home: string) => join(dirname(home), "daemon.sock")
const env = (home: string) => ({ ...process.env, PYLON_HOME: home, PYLON_SOCK: socket(home) })

async function until(check: () => boolean, what: string) {
  const deadline = Date.now() + 8000
  while (!check()) {
    if (Date.now() > deadline) throw Error("Timed out waiting for " + what)
    await Bun.sleep(10)
  }
}

test("user.ask SDK validates suggestions and propagates asyncio cancellation to the transport", () => {
  const proc = Bun.spawnSync([Bun.which("python3.12") ?? "python3", "-B", "-c", `
import asyncio, io, json
from ptc_worker.rpc import RpcTransport
from ptc_worker.sdk.user import UserSDK
async def run():
    out = io.StringIO()
    user = UserSDK(RpcTransport(proto_out=out))
    for args in [("", None), ("Q", "AB"), ("Q", [" "]), ("Q", [1])]:
        try:
            await user.ask(*args)
        except ValueError:
            continue
        raise AssertionError(args)
    task = asyncio.create_task(user.ask("Which?", ["A", "B"]))
    await asyncio.sleep(0)
    assert not task.done()
    task.cancel()
    try:
        await task
    except asyncio.CancelledError:
        pass
    call, cancel = map(json.loads, out.getvalue().splitlines())
    assert call["tool"] == "user.ask" and call["args"] == {"question":"Which?", "options":["A","B"]}
    assert cancel == {"type":"host_cancel", "id":call["id"]}
asyncio.run(run())
`], { cwd: resolve(import.meta.dir, "../python"), timeout: 4000 })
  expect(proc.stderr.toString()).toBe("")
  expect(proc.exitCode).toBe(0)
})

test("user.ask keeps working while pending, accepts free text and stays separate from approvals", async () => {
  await withSessionDaemon(async ({ request, snapshot, replay }) => {
    const session_id = "ask-async"
    await snapshot("session.create", { session_id })
    const ask = await request("prompt.submit", { text: `!import asyncio
pending = asyncio.create_task(user.ask("Which?", ["A", "B"]))
await asyncio.sleep(0)
print("independent", fs.exists("absent"), pending.done())
print("reply", await pending)` }, "question.request")
    expect(ask.payload).toMatchObject({ session_id, question: "Which?", options: ["A", "B"] })
    const { call_id } = ask.payload
    await until(() => replay.some(e => e.type === "ptc.stdout_delta" && e.payload.chunk.includes("independent")), "independent work")
    expect(replay.some(e => e.type === "approval.request")).toBe(false)
    expect((await request("approval.resolve", { call_id, decision: "allow" }, "error")).payload.message).toContain("No pending approval")
    expect((await request("question.resolve", { call_id, answer: " " }, "error")).payload.message).toContain("EmptyAnswer")
    const result = await request("question.resolve", { call_id, answer: '另一个 "C"' }, "ptc.exec_end")
    expect(result.payload.stdout).toContain('independent False False\nreply 另一个 "C"')
    expect(replay.find(e => e.type === "question.resolved")?.payload).toMatchObject({ call_id, status: "answered" })
    expect((await request("question.resolve", { call_id, answer: "late" }, "error")).payload.message).toContain("No pending question")
  })
}, 20_000)

test("user.ask distinguishes cancellation from a turn interrupt, and withdraws both requests", async () => {
  await withSessionDaemon(async ({ request, snapshot, replay }) => {
    await snapshot("session.create", { session_id: "ask-cancel" })
    const ask = await request("prompt.submit", { text: '!print(await user.ask("Optional?"))\nawait user.ask("Next?")' }, "question.request")
    const next = await request("question.resolve", { call_id: ask.payload.call_id, answer: null }, "question.request")
    expect(next.payload.question).toBe("Next?")
    expect(replay.some(e => e.type === "ptc.stdout_delta" && e.payload.chunk.includes("None"))).toBe(true)
    expect(replay.find(e => e.type === "question.resolved")?.payload.status).toBe("cancelled")
    const finished = await request("stream.interrupt", {}, "turn.finished")
    expect(finished.payload.outcome).toBe("interrupted")
    await until(() => replay.some(e => e.type === "question.resolved" && e.payload.call_id === next.payload.call_id && e.payload.status === "interrupted"), "question withdrawal")
  })
}, 20_000)

test("pending questions reach late clients and expire when the last one disconnects", async () => {
  await withSessionDaemon(async ({ request, snapshot, home, ws, replay }) => {
    const session_id = "ask-detach"
    await snapshot("session.create", { session_id })
    const ask = await request("prompt.submit", { text: '!print("detached", await user.ask("Anyone?"))' }, "question.request")
    const other = new DaemonClient({ socketPath: socket(home), workspace: ws })
    // Keep a non-interactive observer attached, as an ACP editor would be.
    const observer = new DaemonClient({ socketPath: socket(home) })
    try {
      await other.connect()
      const pending = other.waitForEvent(e => e.type === "question.request")
      other.attachSession(session_id)
      expect((await pending).payload.call_id).toBe(ask.payload.call_id)
      await observer.connect()
      const observed = observer.waitForEvent(e => e.type === "session.snapshot")
      observer.send("workspace.select", { path: ws, questions: false })
      observer.attachSession(session_id)
      await observed
      await snapshot("session.create", { session_id: "away" })
      const stillPending = other.waitForEvent(e => e.type === "question.request")
      other.attachSession(session_id)
      expect((await stillPending).payload.call_id).toBe(ask.payload.call_id)
      const ended = observer.waitForEvent(e => e.type === "ptc.exec_end")
      other.close()
      expect((await ended).payload.stdout).toBe("detached None\n")
    } finally {
      other.close()
      observer.close()
    }
    replay.length = 0
    await snapshot("session.attach", { session_id })
    expect(replay.some(e => e.type === "question.request")).toBe(false)
  })
}, 20_000)

test("headless exec returns None for a question without waiting for stdin", async () => {
  await withSessionDaemon(async ({ home, ws }) => {
    const proc = Bun.spawn([cliBinary, "exec", '!print(await user.ask("Choose?", ["red"]))'], {
      cwd: ws, env: env(home), stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 10_000,
    })
    const [code, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
    expect(err).toContain("Question cancelled in headless mode")
    expect(out).toBe("None\n")
    expect(code).toBe(0)
  })
}, 20_000)

test("native TUI answers by selection, free text and Esc through the live daemon", async () => {
  await withSessionDaemon(async ({ home, ws, snapshot, request, replay }) => {
    const session_id = "ask-terminal"
    await snapshot("session.create", { session_id })
    const binary = process.env.PYLON_TUI_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylon-tui")
    const screen = new Terminal({ cols: 88, rows: 28, allowProposedApi: true })
    const frame = () => Array.from({ length: screen.rows }, (_, i) => screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
    const decoder = new TextDecoder()
    const proc = Bun.spawn([binary, "--session", session_id], {
      cwd: ws, env: { ...env(home), TERM: "xterm-256color" },
      terminal: { cols: 88, rows: 28, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = proc.terminal!
    const shown = (text: string) => until(() => frame().includes("Question [") && frame().split("\n").some(row => row.trim() === text), text)
    try {
      await request("prompt.submit", { text: `!color = await user.ask("Color?", ["red","blue"])
name = await user.ask("Name?")
extra = await user.ask("Extra?")
print(color, name, extra)` }, "question.request")
      await shown("Color?")
      tty.write("\x1b[B\r")
      await shown("Name?")
      tty.write("Yuki\r")
      await shown("Extra?")
      tty.write("\x1b")
      await until(() => replay.some(e => e.type === "ptc.exec_end"), "terminal response")
      expect(replay.find(e => e.type === "ptc.exec_end")?.payload.stdout).toBe("blue Yuki None\n")
    } finally {
      if (proc.exitCode === null) proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
  })
}, 35_000)
