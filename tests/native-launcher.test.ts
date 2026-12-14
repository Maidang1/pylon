import { cliBinary } from "./helpers/cli"
import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"

const repo = resolve(import.meta.dir, "..")
const root = realpathSync(mkdtempSync("/tmp/pylon-launcher-"))
const checkout = join(root, "checkout")
const workspace = join(root, "workspace with spaces")
const entry = join(checkout, "zig/zig-out/bin/pylon-agent")
const bin = join(checkout, "zig/zig-out/bin")
const tui = join(bin, "pylon-tui")
const home = join(root, "home")
const env: NodeJS.ProcessEnv = { ...process.env, PYLON_HOME: home }
// Test the selected installation, not runtime overrides inherited from a running agent.
delete env.PYLON_DAEMON_BIN
delete env.PYLON_PYTHON_SCRIPT
delete env.PYLON_SOCK
delete env.PYLON_DAEMON_LOG

// Exercise the real entry point and release builder without replacing any developer's Zig artifacts.
beforeAll(() => {
  mkdirSync(workspace)
  mkdirSync(bin, { recursive: true })
  cpSync(join(repo, "zig"), join(checkout, "zig"), {
    recursive: true,
    filter(source) { return !["zig-out", ".zig-cache", ".cache"].includes(source.slice(source.lastIndexOf("/") + 1)) },
  })
  // The CLI-only release build does not build OpenTUI, but Zig resolves build dependencies.
  symlinkSync(join(repo, "zig/.cache"), join(checkout, "zig/.cache"), "dir")
  cpSync(cliBinary, entry)
  cpSync(join(repo, "scripts"), join(checkout, "scripts"), { recursive: true })
  mkdirSync(join(checkout, "python/ptc_worker"), { recursive: true })
  writeFileSync(join(checkout, "python/ptc_worker/runtime.py"), "# worker fixture\n")
  writeFileSync(join(bin, "pylond"), "#!/bin/sh\nexit 1\n", { mode: 0o755 })
  writeFileSync(tui, `#!/bin/sh
[ -x "$PYLON_DAEMON_BIN" ] && [ -r "$PYLON_PYTHON_SCRIPT" ] || exit 2
[ -n "$PYLON_CHANGELOG" ] || exit 3
printf '%s\\n' "$$" "$PWD" "$PYLON_DAEMON_BIN" "$PYLON_PYTHON_SCRIPT" "$PYLON_SOCK" "$#"
printf '%s\\n' "$PYLON_HOME"
if [ -t 0 ] && [ -t 1 ] && [ -t 2 ]; then
  echo terminal-ready
  read -r input
  echo "received=$input"
fi
exit 37
`, { mode: 0o755 })
})
afterAll(() => rmSync(root, { recursive: true, force: true }))

async function checkDispatch(command: string[], packaged = false) {
  const proc = Bun.spawn([...command, "--daemon-socket", "custom.sock", "--cwd", workspace], {
    cwd: root, env: { ...env, PYLON_HOME: "home", PATH: "" }, stdout: "pipe", stderr: "pipe",
  })
  const [code, stdout, stderr] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
  expect(stderr).toBe("")
  expect(code).toBe(37)
  const [pid, cwd, daemon, python, socket, argc, childHome] = stdout.trimEnd().split("\n")
  expect(pid).toBe(String(proc.pid))
  expect(cwd).toBe(workspace)
  expect(socket).toBe(join(root, "custom.sock"))
  expect(argc).toBe("0")
  expect(childHome).toBe(home)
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
  test("native commands run without starting the TUI or requiring Bun on PATH", () => {
    const result = Bun.spawnSync([entry, "--version"], { cwd: workspace, env: { ...env, PATH: "" } })
    expect(result.exitCode).toBe(0)
    expect(result.stdout.toString()).toMatch(/^pylon \S+\n$/)
  })

  test("development handoff preserves cwd, environment, PID and exit status", async () => {
    await checkDispatch([entry])
  })

  test("daemon spawn receives the resolved home after --cwd", () => {
    const daemon = join(bin, "capture-home")
    const daemonHome = join(root, "daemon-home")
    writeFileSync(daemon, `#!/bin/sh
printf '%s\\n' "$PWD" "$PYLON_HOME" "$@" > daemon-launch.txt
echo "daemon startup fixture" >&2
exit 1
`, { mode: 0o755 })
    const result = Bun.spawnSync([entry, "--cwd", workspace, "sessions"], {
      cwd: root, env: { ...env, PYLON_HOME: "daemon-home", PYLON_DAEMON_BIN: daemon },
    })
    expect(result.exitCode).toBe(1)
    const [cwd, childHome, ...args] = readFileSync(join(workspace, "daemon-launch.txt"), "utf8").trimEnd().split("\n")
    expect(cwd).toBe(workspace)
    expect(childHome).toBe(daemonHome)
    expect(args.slice(0, 4)).toEqual(["--socket", join(daemonHome, "pylond.sock"), "--home", daemonHome])
    expect(readFileSync(join(daemonHome, "pylond.log"), "utf8")).toContain("daemon startup fixture")
  })

  test("native process inherits terminal input, output and signals", async () => {
    async function terminalRun(interrupt: boolean) {
      let screen = ""
      const proc = Bun.spawn([entry], {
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

  test("native release extracts its runtime without Bun and changes its cache when the TUI changes", async () => {
    const packed = join(root, "pylon-agent")
    function build() {
      const proc = Bun.spawnSync([process.execPath, "scripts/build-release.ts", "--skip-zig", "--optimize", "debug", "--version", "1.2.3", "--outfile", packed], {
        cwd: checkout, stdout: "pipe", stderr: "pipe",
      })
      if (proc.exitCode) throw new Error(proc.stderr.toString())
    }
    build()
    const version = Bun.spawnSync([packed, "--version"], { cwd: workspace, env: { ...env, PATH: "" } })
    expect(version.exitCode).toBe(0)
    expect(version.stdout.toString()).toBe("pylon 1.2.3\n")
    const help = Bun.spawnSync([packed, "--help"], { cwd: workspace, env: { ...env, PATH: "" } })
    expect(help.exitCode).toBe(0)
    expect(help.stdout.toString()).toContain("pylon-agent daemon restart")
    expect(existsSync(home)).toBe(false)
    const first = await checkDispatch([packed], true)
    expect(await checkDispatch([packed], true)).toBe(first)
    writeFileSync(tui, readFileSync(tui, "utf8") + "# changed TUI\n")
    build()
    const changed = await checkDispatch([packed], true)
    expect(changed).not.toBe(first)
    expect(readFileSync(join(dirname(changed!), "pylon-tui"), "utf8")).toEndWith("# changed TUI\n")
    // A single native executable remains usable after moving it and removing both
    // the build checkout and its already-extracted runtime cache.
    const installed = join(root, "installed launcher")
    renameSync(packed, installed)
    rmSync(checkout, { recursive: true })
    rmSync(home, { recursive: true })
    expect(await checkDispatch([installed], true)).toBe(changed)
  }, 120_000)
})
