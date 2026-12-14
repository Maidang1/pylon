import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

function terminal(f: Fixture, id: string) {
  const screen = new Terminal({ cols: 116, rows: 34, allowProposedApi: true })
  const decoder = new TextDecoder()
  const proc = Bun.spawn([cliBinary, "resume", id], {
    cwd: f.ws,
    env: { ...process.env, HOME: join(f.home, ".."), PYLON_DAEMON_BIN: f.bin, PYLON_HOME: f.home,
      PYLON_SOCK: join(f.home, "../daemon.sock"), TERM: "xterm-256color", COLORTERM: "truecolor" },
    terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
  })
  const tty = proc.terminal!
  const frame = () => Array.from({ length: screen.rows }, (_, i) =>
    screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true, 0, screen.cols)).join("\n")
  async function shown(text: string, visible = true) {
    const deadline = Date.now() + 7000
    while (frame().includes(text) !== visible) {
      if (proc.exitCode != null || Date.now() > deadline) throw Error(`Expected ${text} visible=${visible}\n${frame()}`)
      await Bun.sleep(20)
    }
  }
  return {
    frame, shown,
    resize(cols: number) {
      screen.resize(cols, screen.rows)
      tty.resize(cols, screen.rows)
    },
    write: (text: string) => tty.write(text),
    paste: (text: string) => tty.write(`\x1b[200~${text}\x1b[201~`),
    async close() {
      proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    },
  }
}

test("agents search saved messages, watch a child, deliver follow-up and switch without losing the owner", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "owner", title: "Audit owner" })
    await f.prompt("first line")
    await f.prompt("a later 消息")
    const result = await f.request("prompt.submit", { text: '!await rlm.gather([{"task":"inspect details", "name":"auditor"}])' }, "ptc.exec_end")
    expect(result.payload.ok).toBe(true)
    await f.request("session.rename", { session_id: "owner", title: "Audit owner" }, "session.renamed")
    await f.restart()
    await f.snapshot("session.create", { session_id: "origin", title: "Active chat" })
    await f.prompt("keep this attachment")
    await f.request("session.rename", { session_id: "origin", title: "Active chat" }, "session.renamed")
    const ui = terminal(f, "origin")
    const { shown, write, paste, frame } = ui
    try {
      await shown("answer: keep this attachment")
      write("\x1b[D")
      await shown("Inactive (1)")
      await shown("Ctrl+G messages")
      paste("later 消息")
      await shown("No matching sessions")
      write("\x07")
      await shown("Search messages")
      await shown("Audit owner")
      expect(frame()).not.toContain("Active chat")
      write("\x15")
      await shown("Active chat")
      paste("ANSWER:")
      write(" inspect details")
      await shown("auditor · done")
      expect(frame()).toContain("Audit owner")
      expect(frame()).not.toContain("Active chat")
      write("\x07")
      await shown("No matching sessions")
      write("\x1b")
      await shown("Active chat")
      write("\x1b[B\x1b[1;3C")
      await shown("auditor · done")
      write("\x0f")
      await shown("Spawn program")
      await shown("rlm.gather")
      write("\x1b")
      await shown("Search sessions")
      write("\x1b[B\x1b[B\x0f")
      await shown("rlm.gather")
      write("\x1b")
      await shown("Search sessions")
      write("\x17")
      await shown("Watching · auditor")
      await shown("answer: inspect details")
      const manager = async () => (await f.request("session.list", { scope: "workspace", view: "manager" }, "session.list_result")).payload.sessions
      expect(await manager()).toContainEqual(expect.objectContaining({ id: "owner", status: "inactive" }))
      expect(f.modelInputs).toHaveLength(4)
      write(" ")
      await shown("Reply to auditor")
      ui.resize(56)
      paste("长".repeat(120) + " end of draft")
      await shown("end of draft▏")
      ui.resize(116)
      write("\x15")
      paste("a".repeat(16_385) + " still here")
      await shown("still here▏")
      write("\r")
      await shown("MessageTooLong")
      expect(frame()).toContain("still here▏")
      expect(f.modelInputs).toHaveLength(4)
      write("\x15")
      paste("review the header")
      write("\r")
      await shown("Reply queued")
      write("\x17")
      await shown("Watching · auditor")
      await shown("answer: [Agent message from owner]")
      await shown("review the header")
      expect(f.modelInputs.at(-1)?.at(-1)?.content).toBe("[Agent message from owner]\nreview the header")
      write("\x1b")
      await shown("Search sessions")
      write("\x1b")
      await shown("answer: keep this attachment")
      write("\x1b[D")
      await shown("Search sessions")
      paste("auditor")
      await shown("auditor · done")
      write("\x1b[B\x1b[B\x1b[C")
      await shown("Search sessions", false)
      await shown("review the header")
      expect(f.modelInputs).toHaveLength(5)
    } finally {
      await ui.close()
    }
  })
}, 45_000)

test("agents respect custom shortcuts, separate Factory owners and only archive after confirmation", async () => {
  await withSessionDaemon(async f => {
    const dir = join(f.ws, ".pylon/machines/report")
    mkdirSync(dir, { recursive: true })
    writeFileSync(join(f.home, "keybindings.json"), JSON.stringify({
      "app.agents.factory": "ctrl+y", "app.agents.delete": "ctrl+k", "app.agents.reply": "q", "app.agents.searchContent": "ctrl+p",
    }))
    writeFileSync(join(dir, "machine.toml"), `format = 1
name = "report"
description = "A test run"
version = 1
[states.audit]
entry = true
agent = { prompt = "job.md" }
`)
    writeFileSync(join(dir, "job.md"), "review details")
    await f.snapshot("session.create", { session_id: "owner", title: "Report source" })
    await f.prompt("keep my history")
    await f.request("session.rename", { session_id: "owner", title: "Report source" }, "session.renamed")
    await f.request("factory.control", { action: "enable" }, "factory.activity")
    const run = (await f.request("factory.control", { action: "start", path: dir }, "factory.activity")).payload.runs[0].run_id
    await f.snapshot("session.create", { session_id: "second", title: "Other source" })
    await f.prompt("another root")
    const other = (await f.request("factory.control", { action: "start", path: dir }, "factory.activity")).payload.runs[0].run_id
    const ui = terminal(f, "owner")
    const { shown, write, frame } = ui
    try {
      await shown("answer: keep my history")
      write("\x1b[D")
      await shown("Ctrl+Y Factory")
      await shown("Ctrl+K archive")
      await shown("Ctrl+P messages")
      write("\x07\x10")
      await shown("Search messages")
      write("no q match")
      await shown("no q match")
      await shown("No matching sessions")
      write("\x15\x10")
      await shown("Search sessions")
      write("\x19")
      await shown("Factory · owner (1)")
      await shown(run)
      expect(frame()).not.toContain(other)
      write("\x19")
      await shown("Factory · workspace (2)")
      await shown(other)
      write("\x1b")
      await shown("Search sessions")
      write("q")
      await shown("Reply to Report source")
      write("\x1b")
      await shown("Search sessions")
      write("\x0b")
      await shown("Archive Report source?")
      write("\x1b")
      await shown("Search sessions")
      const archived = async () => (await f.request("session.list", { scope: "workspace", view: "manager", archived: true }, "session.list_result")).payload.sessions
      expect(await archived()).toHaveLength(0)
      write("\x01")
      await shown("y confirm archive")
      write("y")
      await shown("Report source", false)
      expect(await archived()).toContainEqual(expect.objectContaining({ id: "owner" }))
      write("\x0c")
      await shown("Search archived sessions")
      await shown("Report source")
      write("\x01")
      await shown("Report source", false)
      expect(await archived()).toHaveLength(0)
      write("\x0c")
      await shown("Report source")
      write("\x19")
      await shown("Factory · owner (1)")
      write("\r")
      await shown("Start → audit  done")
    } finally {
      await ui.close()
    }
  })
}, 45_000)
