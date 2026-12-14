import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("nightly, local archives and rollback use the isolated npm prefix and retain their source", async () => {
  await withSessionDaemon(async ({ home, ws, bin, snapshot }) => {
    const tools = join(home, "bin")
    mkdirSync(tools)
    const calls = join(home, "calls")
    const current = join(home, "current")
    writeFileSync(current, "1.2.0")
    writeFileSync(join(tools, "npm"), `#!/bin/sh
echo "$*" >> "$PYLON_HOME/calls"
case "$*" in
  "prefix -g") echo "$PYLON_HOME";;
  "view @madinah/pylon-agent@nightly version --json") echo '"1.3.0-nightly.1"';;
  "install -g --include=optional @madinah/pylon-agent@nightly") echo 1.3.0-nightly.1 > "$PYLON_HOME/current";;
  "install -g --include=optional @madinah/pylon-agent@1.2.0") echo 1.2.0 > "$PYLON_HOME/current";;
  "install -g --include=optional "*"local.tgz") echo 1.4.0 > "$PYLON_HOME/current";;
  *) exit 42;;
esac
`, { mode: 0o755 })
    writeFileSync(join(tools, "pylon-agent"), `#!/bin/sh
case "$*" in
  --version) echo "pylon $(cat "$PYLON_HOME/current")";;
  --help) echo 'pylon-agent daemon restart';;
  "daemon restart") echo restart >> "$PYLON_HOME/calls";;
  *) exit 43;;
esac
`, { mode: 0o755 })
    const env = { ...process.env, PATH: tools + ":" + process.env.PATH, PYLON_DAEMON_BIN: bin, PYLON_HOME: home,
      PYLON_SOCK: join(home, "../daemon.sock"), TERM: "xterm-256color", COLORTERM: "truecolor" }
    const update = (...args: string[]) => Bun.spawnSync([cliBinary, "update", ...args], { env, cwd: ws, stdin: "ignore" })
    expect(update("--nightly").exitCode).toBe(1)
    expect(existsSync(calls)).toBe(false)
    expect(update("--nightly", "--force").exitCode).toBe(0)
    expect(update("--check").stdout.toString()).toContain("npm nightly: 1.3.0-nightly.1")
    expect(update("--rollback").exitCode).toBe(0)
    expect(readFileSync(current, "utf8").trim()).toBe("1.2.0")
    mkdirSync(join(ws, "package"))
    writeFileSync(join(ws, "package/package.json"), JSON.stringify({ name: "@madinah/pylon-agent", version: "1.4.0" }))
    expect(Bun.spawnSync(["tar","czf","local.tgz","package/package.json"], {cwd: ws}).exitCode).toBe(0)
    const source = "https://example.org/local.tgz"
    expect(update("--archive", "local.tgz", "--source", source).exitCode).toBe(0)
    expect(JSON.parse(readFileSync(join(home, "update-receipt.json"), "utf8"))).toMatchObject({ source, installed: "1.4.0" })

    await snapshot("session.create", { session_id: "update-client" })
    const screen = new Terminal({ cols: 125, rows: 33, allowProposedApi: true })
    const proc = Bun.spawn([cliBinary, "resume", "update-client"], { cwd: ws, env,
      terminal: { cols: 125, rows: 33, data(_tty, bytes) { screen.write(bytes) } } })
    const tty = proc.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, i) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
    async function shown(text: string, show = true) {
      const start = Date.now()
      while (frame().includes(text) !== show) {
        if (proc.exitCode != null || Date.now() - start > 7000) throw Error("Expected " + text + "\n" + frame())
        await Bun.sleep(15)
      }
    }
    async function submit(command: string) {
      tty.write("\x1b[200~" + command + "\x1b[201~")
      await shown("› " + command)
      tty.write("\r")
    }
    try {
      await shown("›")
      await submit("/nightly off")
      await shown("Update channel · stable")
      await submit("/nightly on")
      await shown("Update channel · nightly")
      await submit("/update")
      await shown("Update Pylon?")
      tty.write("n")
      await shown("Update Pylon?", false)
      expect(readFileSync(current, "utf8").trim()).toBe("1.4.0")
      const before = readFileSync(calls, "utf8")
      await submit("/update")
      await shown("Update Pylon?")
      tty.write("y")
      await shown("Update installed.")
      const added = readFileSync(calls, "utf8").slice(before.length)
      expect(added).toContain("install -g --include=optional @madinah/pylon-agent@nightly")
      expect(added).not.toContain("restart")
    } finally {
      proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
  })
}, 45000)
