import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { mkdirSync, unlinkSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"

test("native hotkeys, browser hints and theme colors track project overrides and live reload", async () => {
  await withSessionDaemon(async f => {
    const project = join(f.ws, ".pylon")
    mkdirSync(join(project, "themes"), { recursive: true })
    const keys = join(project, "keybindings.json")
    const theme = join(f.ws, "custom.json")
    const color = (bg: string) => writeFileSync(theme, JSON.stringify({ name: "custom", colors: { bg } }))
    color("#112233")
    writeFileSync(join(project, "themes/hidden.json"), JSON.stringify({ name: "hidden", colors: {} }))
    writeFileSync(join(f.home, "keybindings.json"), JSON.stringify({
      "app.session.resume": "ctrl+g", "app.agents.rename": "ctrl+y", "app.hotkeys": "f2",
    }))
    writeFileSync(keys, JSON.stringify({ resume: "ctrl+x", newLine: "ctrl+o" }))
    await f.snapshot("session.create", { session_id: "bindings" })
    await f.prompt("prior reply")
    const screen = new Terminal({ cols: 126, rows: 42, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, "--theme", theme, "--no-themes", "--resume", "bindings"], {
      cwd: f.ws, env: {
        ...process.env, HOME: join(f.home, ".."), PYLON_HOME: f.home, PYLON_SOCK: join(f.home, "../daemon.sock"),
        PYLON_DAEMON_BIN: f.bin, TERM: "xterm-256color", COLORTERM: "truecolor",
      },
      terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = proc.terminal!
    const line = (y: number) => screen.buffer.active.getLine(screen.buffer.active.viewportY + y)
    const frame = () => Array.from({ length: screen.rows }, (_, i) => line(i)?.translateToString(true)).join("\n")
    const bg = () => line(0)?.getCell(0)?.getBgColor()
    async function visible(text: string, present = true) {
      const start = Date.now()
      while (frame().includes(text) !== present) {
        if (proc.exitCode != null || Date.now() - start > 6000) throw Error("Waiting for " + text + "\n" + frame())
        await Bun.sleep(20)
      }
    }
    const paste = (value: string) => tty.write("\x1b[200~" + value + "\x1b[201~")
    async function command(value: string) {
      paste(value)
      await visible("› " + value)
      tty.write("\r")
    }
    try {
      await visible("answer: prior reply")
      expect(bg()).toBe(0x112233)
      await command("/hotkeys")
      await visible("app.session.resume")
      expect(frame()).toContain("Ctrl+X")
      expect(frame()).toContain("Ctrl+O")
      tty.write("\x1bOQ") // F2 closes the guide, even with the help panel focused.
      await visible("Keyboard shortcuts", false)
      tty.write("\x1b[D\x07\x18")
      await visible("Ctrl+Y rename")
      tty.write("\x19")
      await visible("Rename")
      tty.write("\x1b")
      await visible("Search sessions")
      tty.write("\x1b")
      await visible("Search sessions", false)
      paste("line one")
      tty.write("\x0f")
      paste("line two")
      tty.write("\r")
      await visible("answer: line one")
      expect(f.modelInputs.at(-1)!.at(-1)?.content).toBe("line one\nline two")
      color("#445566")
      unlinkSync(keys)
      await command("/reload")
      await visible("Reloaded keybindings, themes")
      expect(bg()).toBe(0x445566)
      tty.write("\x1bOQ")
      await visible("app.session.resume")
      expect(frame()).toContain("Ctrl+G")
      expect(frame()).not.toContain("Ctrl+X")
      tty.write("\x1b")
      await visible("Keyboard shortcuts", false)
      tty.write("\x18")
      paste("draft")
      await visible("› draft")
      tty.write("\x15\x07")
      await visible("Search sessions")
      tty.write("\x1b")
      await visible("Search sessions", false)
      writeFileSync(keys, "{")
      writeFileSync(theme, "bad json")
      await command("/reload")
      await visible("Kept previous keybindings")
      await visible("Kept previous theme")
      expect(bg()).toBe(0x445566)
      tty.write("\x07")
      await visible("Search sessions")
      expect(f.modelInputs).toHaveLength(2)
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
      screen.dispose()
    }
  })
}, 35_000)
