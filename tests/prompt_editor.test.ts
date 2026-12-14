import { expect, test } from "bun:test"
import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { editor } from "./helpers/prompt-terminal"

test("Ctrl+S keeps manual and live drafts separate across sessions, rejection and delayed admission", async () => {
  const t = await editor()
  try {
    t.key("\x13")
    await t.seen("No prompt to stash")
    t.paste("manual-one")
    t.key("\x13")
    await t.seen("Stashed prompt")
    t.paste("live-one")
    t.key("\x13")
    await t.seen("Prompt stash already has a draft")
    await t.attach("two")
    expect(t.frame()).not.toContain("live-one")
    t.paste("manual-two")
    t.key("\x13")
    await t.seen("Stashed prompt")
    await t.attach("one")
    await t.seen("› live-one")
    t.key("\r")
    expect(await t.request("prompt.submit")).toMatchObject({ text: "live-one" })
    expect(t.frame()).not.toContain("manual-one")
    t.send("error", { message: "fixture rejected" })
    await t.seen("› live-one")
    await t.seen("fixture rejected")
    t.key("\r")
    await t.request("prompt.submit", 2)
    t.send("turn.accepted", {})
    await t.seen("› manual-one")
    await t.attach("two")
    expect(t.frame()).not.toContain("manual-two")
    t.paste("sent-two")
    t.key("\r")
    await t.request("prompt.submit", 3)
    t.paste("typed-ahead")
    await t.seen("› typed-ahead")
    t.send("turn.accepted", {})
    await t.seen("sent-two")
    expect(t.frame()).toContain("› typed-ahead")
    t.key("\x15\x13")
    await t.seen("› manual-two")
    expect(t.count("prompt.submit")).toBe(3)
    t.key("\x07")
    await t.seen("No editor configured")
    expect(t.frame()).toContain("› manual-two")
  } finally { await t.close() }
}, 20_000)

test("stash exits a queue preview and waits for delivery of a follow-up or steering message", async () => {
  const t = await editor()
  try {
    t.send("daemon.status", { state: "running" })
    t.send("prompt.queue_state", { items: [{ lane: "followUp", index: 0, text: "queued-row" }], internal: 0, suspended: false })
    await t.seen("Working")
    t.paste("real-draft")
    t.key("\x1b[1;3A") // Alt+Up
    await t.seen("› queued-row")
    t.key("\x13\r")
    await t.seen("Stashed prompt")
    t.paste("afterward")
    t.key("\x1b[13;3u") // Alt+Enter
    expect(await t.request("prompt.queue")).toEqual({ text: "afterward" })
    expect(t.frame()).not.toContain("› real-draft")
    t.send("prompt.received", { delivery: "queued" })
    await t.seen("› real-draft")
    t.key("\x13")
    t.paste("steer-now")
    t.key("\r")
    expect(await t.request("prompt.steer")).toEqual({ text: "steer-now" })
    t.send("prompt.received", { delivery: "steered" })
    await t.seen("› real-draft")
    t.key("\x1b[1;3A")
    await t.seen("› queued-row")
    await t.attach("two")
    await t.attach("one")
    await t.seen("› real-draft")
    expect(t.frame()).not.toContain("queued-row")
    expect(t.count("prompt.queue_mutate")).toBe(0)
    expect(t.count("stream.interrupt")).toBe(0)
  } finally { await t.close() }
}, 20_000)

const fixture = [
  "import json, os, pathlib, signal, sys, termios",
  "signal.alarm(6)",
  "p = pathlib.Path(sys.argv[-1])",
  "mode = termios.tcgetattr(0)[3]",
  "report = dict(args=sys.argv[1:-1], file=str(p), mode=p.stat().st_mode & 0o777, text=p.read_text(),",
  "              tty=all(os.isatty(i) for i in range(3)), cooked=bool(mode & termios.ICANON))",
  "log = pathlib.Path('report.json')",
  "attempt = 2 if log.exists() else 1",
  "log.write_text(json.dumps(report))",
  "print('FIXTURE EDITOR READY', attempt, flush=True)",
  "line = input()",
  "p.write_text(line + '\\n\\n')",
  "sys.exit(7 if line == 'fail' else 0)",
].join("\n")

test("Ctrl+G gives VISUAL the cooked terminal, expands pastes once and keeps attachments private", async () => {
  const t = await editor("python3 helper.py --wait", "/usr/bin/false")
  try {
    writeFileSync(join(t.root, "helper.py"), fixture)
    const snippet = "one\ntwo\nthree\nfour\nfive"
    t.paste(snippet)
    t.paste("GIF89a")
    t.paste("  draft with spaces  ")
    t.key("\x13")
    await t.seen("Stashed prompt")
    t.key("\x13")
    await t.seen("[Pasted #1")
    t.key("\x07")
    await t.seen("FIXTURE EDITOR READY")
    const report = JSON.parse(readFileSync(join(t.root, "report.json"), "utf8"))
    expect(report).toMatchObject({
      args: ["--wait"], tty: true, cooked: true, mode: 0o600,
      text: snippet + "\n\n  draft with spaces  ",
    })
    expect(report.file.endsWith(".md")).toBe(true)
    t.key("edited-value\r")
    await t.seen("› edited-value")
    expect(existsSync(report.file)).toBe(false)
    expect(t.frame()).not.toContain("[Pasted #")
    expect(t.count("prompt.submit")).toBe(0)
    t.paste("tail")
    t.key("\r")
    expect(await t.request("prompt.submit")).toEqual({ text: "edited-value\ntail", images: ["data:image/gif;base64,R0lGODlh"] })
  } finally { await t.close() }
}, 20_000)

test("EDITOR fallback, failure and Ctrl+C return control without replacing the draft", async () => {
  const t = await editor("", "python3 helper.py")
  try {
    writeFileSync(join(t.root, "helper.py"), fixture)
    t.paste("original")
    t.key("\x07")
    await t.seen("FIXTURE EDITOR READY")
    t.key("fail\r")
    await t.seen("External editor exited with status 7")
    expect(t.frame()).toContain("› original")
    expect(readdirSync(t.tmp)).toEqual([])
    t.key("\x07")
    // The primary terminal still contains the preceding editor's output.
    await t.seen("FIXTURE EDITOR READY 2")
    t.key("\x03")
    await t.seen("› original")
    t.paste("-resumed")
    t.key("\r")
    expect(await t.request("prompt.submit")).toEqual({ text: "original-resumed" })
    expect(readdirSync(t.tmp)).toEqual([])
  } finally { await t.close() }
}, 20_000)

test("an editor launch error removes the temporary file and leaves the terminal usable", async () => {
  const t = await editor("./missing-editor")
  try {
    t.paste("before")
    t.key("\x07")
    await t.seen("Your draft was kept")
    expect(readdirSync(t.tmp)).toEqual([])
    t.paste("-after")
    t.key("\r")
    expect(await t.request("prompt.submit")).toEqual({ text: "before-after" })
  } finally { await t.close() }
}, 20_000)
