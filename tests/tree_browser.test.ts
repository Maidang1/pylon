import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type Entry = {
  id: number, parent_id: number | null, turn_id: number | null, kind: string, text: string,
  label: string | null, label_ts_ms: number | null, active: boolean
}
async function tree(f: Fixture, set_label?: { entry_id: number, label?: string | null }) {
  const { payload } = await f.request("session.tree", { set_label }, "session.tree_result")
  return payload as { current_turn_id: number, label_entry_id: number | null, entries: Entry[] }
}

async function populate(f: Fixture, session_id: string) {
  await f.snapshot("session.create", { session_id })
  await f.prompt("root question")
  await f.prompt("discarded question")
  await f.undo()
  const [output] = await Promise.all([
    f.request("prompt.submit", { text: "!print(6 * 7)" }, "ptc.exec_end"),
    f.waitForIdle(),
  ])
  expect(output.payload.stdout).toBe("42\n")
  const sentinel = join(f.ws, "untouched")
  writeFileSync(sentinel, "manual contents")
  const journal = join(f.home, "sessions", session_id + ".jsonl")
  const before = readFileSync(journal, "utf8")
  return () => {
    expect(readFileSync(sentinel, "utf8")).toBe("manual contents")
    expect(readFileSync(journal, "utf8")).toBe(before)
    expect(f.modelInputs).toHaveLength(2)
  }
}

test("labels survive restart on inactive entries without changing context, journal, workspace or redo", async () => {
  await withSessionDaemon(async f => {
    const session_id = "tree-labels"
    const unchanged = await populate(f, session_id)
    const { entries, current_turn_id } = await tree(f)
    const old = entries.find(e => e.kind === "assistant" && !e.active)!
    expect(old.text).toBe("answer: discarded question")
    expect(entries.find(e => e.id === old.turn_id)).toMatchObject({ kind: "user", active: false })
    expect(entries.find(e => e.kind === "tool")).toMatchObject({ active: true, turn_id: current_turn_id, text: expect.stringContaining("42") })
    expect(entries.some(e => e.kind === "settings" && e.text.includes("Usage"))).toBe(true)
    expect(entries.every(e => e.parent_id === null || entries.some(parent => parent.id === e.parent_id))).toBe(true)
    const entry_id = old.id
    const changed = await tree(f, { entry_id, label: "  旧分支 🔎  " })
    expect(changed).toMatchObject({ label_entry_id: entry_id, current_turn_id })
    const labeled = changed.entries.find(e => e.id === entry_id)!
    expect(labeled.label).toBe("旧分支 🔎")
    expect(labeled.label_ts_ms).toBeGreaterThan(0)
    for (const [payload, message] of [
      [{ set_label: { entry_id: 9999999, label: "gone" } }, "UnknownTreeEntry"],
      [{ set_label: { entry_id, label: "bad\nlabel" } }, "ExpectedSingleLineLabel"],
      [{ action: "switch", turn_id: old.turn_id, set_label: { entry_id, label: "not saved" } }, "LabelCannotNavigate"],
    ] as const) expect((await f.request("session.tree", payload, "error")).payload.message).toContain(message)
    unchanged()
    await f.restart()
    await f.snapshot("session.attach", { session_id })
    expect((await tree(f)).entries.find(e => e.id === entry_id)).toEqual(labeled)
    expect((await tree(f, { entry_id, label: "renamed" })).entries.find(e => e.id === entry_id)?.label).toBe("renamed")
    expect((await tree(f, { entry_id, label: null })).entries.find(e => e.id === entry_id)).toMatchObject({ label: null, label_ts_ms: null })
    unchanged()
    await f.undo()
    await tree(f, { entry_id, label: "private marker" })
    expect((await f.snapshot("session.inspect")).payload.redo_available).toBe(true)
    await Promise.all([f.waitForIdle(), f.request("session.redo", {}, "session.restore_result")])
    expect((await tree(f)).current_turn_id).toBe(current_turn_id)
    await f.prompt("continue")
    expect(JSON.stringify(f.modelInputs.at(-1))).not.toContain("private marker")
    expect(readFileSync(join(f.ws, "untouched"), "utf8")).toBe("manual contents")
  })
}, 30000)

test("real PTY browses and labels off-path history using the tree bindings without running a turn", async () => {
  await withSessionDaemon(async f => {
    const session_id = "tree-pty"
    const unchanged = await populate(f, session_id)
    const { home, ws, bin } = f
    const { entries } = await tree(f)
    const count = entries.filter(e => e.kind !== "settings").length
    const old = entries.find(e => e.kind === "assistant" && !e.active)!
    const screen = new Terminal({ cols: 148, rows: 46, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, "resume", session_id], {
      cwd: ws,
      env: { ...process.env, PYLON_DAEMON_BIN: bin, PYLON_HOME: home, PYLON_SOCK: join(home, "../daemon.sock"),
        TERM: "xterm-256color", COLORTERM: "truecolor" },
      terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = proc.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, i) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
    async function shown(text: string | RegExp, visible = true) {
      const start = Date.now()
      while ((typeof text === "string" ? frame().includes(text) : text.test(frame())) !== visible) {
        if (proc.exitCode != null || Date.now() - start > 5000) throw Error("Expected " + text + " visibility " + visible + "\n" + frame())
        await Bun.sleep(20)
      }
    }
    const paste = (text: string) => tty.write("\x1b[200~" + text + "\x1b[201~")
    try {
      await shown("root question")
      paste("/tree")
      await shown("› /tree")
      tty.write("\r")
      await shown("Conversation branches (3) [user-only]")
      tty.write("\x04")
      await shown("Conversation branches (" + count + ") [default]")
      await shown("Shift+L label")
      await shown("tool  Python")
      tty.write("\x14") // Ctrl+T
      await shown("[no-tools]")
      await shown("tool  Python", false)
      tty.write("\x0f") // Ctrl+O
      await shown("(3) [user-only]")
      tty.write("\x01")
      await shown("(" + entries.length + ") [all]")
      await shown("settings  Usage")
      tty.write("\x04")
      await shown("[default]")
      tty.write("\x1b[H\x1b[1;5D") // Home, Ctrl+Left
      await shown("(1) [default]")
      await shown("⊞")
      tty.write("\x1b[1;5C")
      await shown("(" + count + ") [default]")
      tty.write("\x1b[F") // End, last inactive sibling
      await shown("Turn #" + old.turn_id + " · off branch")
      tty.write("L")
      await shown("Edit label · #" + old.id)
      paste("旧分支 🔍")
      await shown("旧分支 🔍")
      tty.write("\x7f")
      await shown("旧分支 🔍", false)
      tty.write("\r")
      await shown("[旧分支]")
      tty.write("\x0c")
      await shown("(1) [labeled-only]")
      await shown(/\[旧分支\] #\d+ assistant/)
      tty.write("T")
      await shown(/\[旧分支\] \d\d:\d\d #\d+ assistant/)
      tty.write("\x15")
      await shown("(3) [user-only]")
      tty.write("\x15")
      await shown("[default]")
      paste("disCARded 旧分支")
      await shown("(1) [default]")
      await shown("answer: discarded question")
      tty.write("\x1b")
      await shown("(" + count + ") [default]")
      tty.write("L")
      await shown("Edit label · #" + old.id)
      await shown("旧分支▏")
      tty.write("\x15")
      await shown("Leave empty to remove")
      tty.write("\x1b")
      await shown("Edit label", false)
      await shown("[旧分支]")
      tty.write("\r")
      await shown("Summarize branch?")
      await shown("No summary")
      tty.write("\x1b[A\r")
      await shown("Optional instructions for the summary")
      paste("focus on local files")
      await shown("focus on local files")
      tty.write("\x1b")
      await shown("Summarize branch?")
      tty.write("\x1b")
      await shown("Turn #" + old.turn_id + " · off branch")
      tty.write("\x1b")
      await shown("Conversation branches", false)
      writeFileSync(join(home, "settings.json"), JSON.stringify({ treeFilterMode: "labeled-only" }))
      paste("/tree")
      await shown("› /tree")
      tty.write("\r")
      await shown("Conversation branches (1) [labeled-only]")
      await shown("[旧分支]")
      expect((await tree(f)).entries.find(e => e.id === old.id)?.label).toBe("旧分支")
      unchanged()
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
      screen.dispose()
    }
  })
}, 30000)
