import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"

const repo = resolve(import.meta.dir, "..")
const root = realpathSync(mkdtempSync("/tmp/pylon-launcher-"))
const checkout = join(root, "checkout")
const workspace = join(root, "workspace with spaces")
const entry = join(checkout, "src/index.ts")
const bin = join(checkout, "zig/zig-out/bin")
const tui = join(bin, "pylon-tui")
const home = join(root, "home")
const env = { ...process.env, PYLON_HOME: home }

// Exercise the real entry point and release builder without replacing any developer's Zig artifacts.
beforeAll(() => {
  mkdirSync(workspace)
  mkdirSync(bin, { recursive: true })
  cpSync(join(repo, "src"), join(checkout, "src"), { recursive: true })
  cpSync(join(repo, "site/public/favicon.svg"), join(checkout, "site/public/favicon.svg"))
  cpSync(join(repo, "scripts/build-release.ts"), join(checkout, "scripts/build-release.ts"))
  mkdirSync(join(checkout, "node_modules"))
  symlinkSync(join(repo, "node_modules/@agentclientprotocol"), join(checkout, "node_modules/@agentclientprotocol"))
  mkdirSync(join(checkout, "python/ptc_worker"), { recursive: true })
  writeFileSync(join(checkout, "python/ptc_worker/runtime.py"), "# worker fixture\n")
  writeFileSync(join(bin, "pylond"), "#!/bin/sh\nexit 1\n", { mode: 0o755 })
  writeFileSync(tui, `#!/bin/sh
[ -x "$PYLON_DAEMON_BIN" ] && [ -r "$PYLON_PYTHON_SCRIPT" ] || exit 2
printf '%s\\n' "$$" "$PWD" "$PYLON_DAEMON_BIN" "$PYLON_PYTHON_SCRIPT" "$PYLON_SOCK" "$#"
if [ -t 0 ] && [ -t 1 ] && [ -t 2 ]; then
  echo terminal-ready
  read -r input
  echo "received=$input"
fi
exit 37
`, { mode: 0o755 })
})
afterAll(() => rmSync(root, { recursive: true, force: true }))

function checkDispatch(command: string[], packaged: boolean) {
  const proc = Bun.spawnSync([...command, "--daemon-socket", "custom.sock", "--cwd", workspace], {
    cwd: root, env, stdout: "pipe", stderr: "pipe",
  })
  expect(proc.stderr.toString()).toBe("")
  expect(proc.exitCode).toBe(37)
  const [pid, cwd, daemon, python, socket, argc] = proc.stdout.toString().trimEnd().split("\n")
  expect(pid).toBe(String(proc.pid))
  expect(cwd).toBe(workspace)
  expect(socket).toBe(join(root, "custom.sock"))
  expect(argc).toBe("0")
  if (packaged) {
    expect(daemon).toStartWith(join(home, "runtime") + "/")
    expect(python).toBe(join(dirname(daemon!), "python/ptc_worker/runtime.py"))
  } else {
    expect(daemon).toBe(join(bin, "pylond"))
    expect(python).toBe(join(checkout, "python/ptc_worker/runtime.py"))
  }
  return daemon
}

describe("native launcher", () => {
  test("TS commands run without starting the native TUI", () => {
    const result = Bun.spawnSync([process.execPath, entry, "--version"], { cwd: workspace, env })
    expect(result.exitCode).toBe(0)
    expect(result.stdout.toString()).toBe("pylon dev\n")
  })

  test("development handoff preserves cwd, environment, PID and exit status", () => {
    checkDispatch([process.execPath, entry], false)
  })

  test("native process inherits terminal input, output and signals", async () => {
    async function terminalRun(interrupt: boolean) {
      let screen = ""
      const proc = Bun.spawn([process.execPath, entry], {
        cwd: workspace, env,
        terminal: { cols: 100, rows: 30, data(_tty, bytes) { screen += Buffer.from(bytes).toString() } },
      })
      try {
        for (let i = 0; i < 100 && !screen.includes("terminal-ready"); i++) await Bun.sleep(20)
        expect(screen).toContain("terminal-ready")
        expect(screen).toStartWith(`${proc.pid}\r\n`)
        if (interrupt) {
          proc.kill("SIGTERM")
          await proc.exited
          expect(proc.signalCode).toBe("SIGTERM")
        } else {
          proc.terminal!.write("typed input\n")
          expect(await proc.exited).toBe(37)
          expect(screen).toContain("received=typed input")
        }
      } finally {
        proc.kill()
        proc.terminal?.close()
      }
    }
    await terminalRun(false)
    await terminalRun(true)
  })

  test("packaged launcher extracts its runtime outside the checkout and hashes TUI changes", () => {
    const packed = join(root, "pylon-agent")
    function build() {
      const proc = Bun.spawnSync([process.execPath, "scripts/build-release.ts", "--skip-zig", "--version", "1.2.3", "--outfile", packed], {
        cwd: checkout, stdout: "pipe", stderr: "pipe",
      })
      if (proc.exitCode) throw new Error(proc.stderr.toString())
    }
    build()
    const version = Bun.spawnSync([packed, "--version"], { cwd: workspace, env })
    expect(version.stdout.toString()).toBe("pylon 1.2.3\n")
    expect(existsSync(home)).toBe(false)
    const first = checkDispatch([packed], true)
    expect(checkDispatch([packed], true)).toBe(first)
    writeFileSync(tui, readFileSync(tui, "utf8") + "# changed TUI\n")
    build()
    expect(checkDispatch([packed], true)).not.toBe(first)
  }, 60_000)
})
