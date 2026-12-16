import { expect, test } from "bun:test"
import { constants, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"

async function isolated(run: (f: ReturnType<typeof host>) => Promise<void>) {
  const f = host()
  try { await run(f) } finally { await f.dispose() }
}

function host() {
  const root = mkdtempSync("/tmp/pylon-host-test-")
  const home = join(root, "home")
  const ws = join(root, "workspace")
  const socket = join(home, "pylond.sock")
  mkdirSync(home)
  mkdirSync(ws)
  // Both the fixture and the CLI's stale-service check must use the same
  // immutable build even if another build replaces zig-out during a turn.
  const daemon = join(root, "pylond")
  copyFileSync(process.env.PYLON_DAEMON_BIN ?? resolve(cliBinary, "../pylond"), daemon, constants.COPYFILE_FICLONE)
  const python = process.env.PYLON_PYTHON_SCRIPT ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py")
  const env = { PATH: process.env.PATH, HOME: root, PYLON_HOME: home, PYLON_DAEMON_BIN: daemon, PYLON_PYTHON_SCRIPT: python }
  const children: Bun.Subprocess[] = []
  async function start(path = socket, state = home) {
    mkdirSync(state, { recursive: true })
    writeFileSync(join(state, "config.json"), JSON.stringify({ api_key: "mock", base_url: "http://127.0.0.1:1/v1", model: "mock" }))
    const proc = Bun.spawn([daemon, "--home", state, "--socket", path, "--workspace", ws, "--python-script", python], {
      cwd: ws, env: { ...env, PYLON_HOME: state, PYLON_SOCK: path }, stdin: "ignore", stdout: "ignore", stderr: "pipe",
    })
    children.push(proc)
    for (let i = 0; i < 250 && !existsSync(path + ".pid"); i++) {
      if (proc.exitCode !== null) throw Error(await new Response(proc.stderr).text())
      await Bun.sleep(20)
    }
    expect(Number(readFileSync(path + ".pid", "utf8"))).toBe(proc.pid)
    return proc
  }
  async function cli(args: string[], expected = 0) {
    const proc = Bun.spawn([cliBinary, ...args], { cwd: ws, env, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 22_000 })
    const [code, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
    expect(code, out + err).toBe(expected)
    return { out, err }
  }
  async function json(args: string[], expected = 0) {
    return JSON.parse((await cli([...args, "--json"], expected)).out)
  }
  async function dispose() {
    for (const proc of children) {
      if (proc.exitCode === null && proc.signalCode === null) proc.kill("SIGKILL")
      await proc.exited
    }
    rmSync(root, { recursive: true, force: true })
  }
  return { root, home, socket, start, cli, json, dispose }
}

test("host status and doctor do not launch services, shutdown confirms and targets only the selected daemon", async () => {
  await isolated(async ({ root, socket, start, cli, json }) => {
    expect(await json(["status"])).toEqual([])
    expect((await cli(["status", "--other"], 1)).err).toContain("Unknown option")
    expect(await json(["doctor"])).toEqual([])
    expect(await json(["shutdown"])).toEqual({ stopped: [], failed: [] })
    expect(existsSync(socket)).toBeFalse()
    const first = await start()
    const sibling = join(root, "probe.sock")
    const other = await start(sibling, join(root, "other"))
    const rows = await json(["status"])
    expect(rows).toMatchObject([{ socketPath: socket, pid: first.pid, pidSource: "listener", isDefault: true, sessionCount: 0, status: "current", protocolVersion: 1 }])
    expect((await json(["doctor"]))[0].pid).toBe(first.pid)
    expect((await json(["daemon", "status"])).status).toBe("running")
    expect(await json(["doctor", "--fix"])).toMatchObject({ reaped: [], skipped: [{ socketPath: socket, reason: "default background service" }] })
    expect((await cli(["shutdown"], 1)).err).toContain("confirmation")
    expect((await json(["shutdown"], 1)).failed[0].reason).toContain("confirmation required")
    expect(first.exitCode).toBeNull()
    expect(await json(["--daemon-socket", sibling, "shutdown", "--force"])).toMatchObject({ stopped: [{ socketPath: sibling }], failed: [] })
    expect(await other.exited).toBe(0)
    expect(first.exitCode).toBeNull()
    expect((await json(["shutdown", "--force"])).failed).toEqual([])
    expect(await first.exited).toBe(0)
    expect(existsSync(socket)).toBeFalse()
    expect(await json(["status"])).toEqual([])
  })
}, 35_000)

test("doctor removes actual crash remnants, preserves regular files, symlinks and unverified pids", async () => {
  await isolated(async ({ root, socket, start, json }) => {
    const proc = await start()
    proc.kill("SIGKILL")
    await proc.exited
    expect(existsSync(socket)).toBeTrue()
    expect(existsSync(socket + ".pid")).toBeTrue()
    expect((await json(["status"]))[0].status).toBe("orphan-file")
    expect(await json(["doctor", "--fix"])).toMatchObject({ reaped: [{ socketPath: socket }], skipped: [] })
    expect(existsSync(socket)).toBeFalse()
    expect(existsSync(socket + ".pid")).toBeFalse()
    writeFileSync(socket, "keep")
    const link = join(root, "link.sock")
    symlinkSync(socket, link)
    for (const path of [socket, link]) {
      const pin = ["--daemon-socket", path]
      expect((await json([...pin, "doctor", "--fix"])).reaped).toEqual([])
      expect((await json([...pin, "shutdown", "--force"], 1)).failed).toHaveLength(1)
      expect(readFileSync(path, "utf8")).toBe("keep")
    }
    const wrong = join(root, "wrong.sock")
    const second = await start(wrong, join(root, "second"))
    const decoy = Bun.spawn(["sleep", "30"], { cwd: root, env: { PATH: process.env.PATH, HOME: root } })
    try {
      writeFileSync(wrong + ".pid", String(decoy.pid))
      const report = await json(["--daemon-socket", wrong, "shutdown", "--force"], 1)
      expect(report.failed[0].reason).toContain("verify")
      expect(second.exitCode).toBeNull()
      expect(decoy.exitCode).toBeNull()
    } finally {
      decoy.kill()
      await decoy.exited
    }
  })
}, 30_000)

test("doctor reaps only idle secondary daemons, retaining a session and primary service", async () => {
  await isolated(async ({ root, home, socket, start, cli, json }) => {
    const primary = await start()
    const idle = join(home, "pylond-idle.sock")
    const inUse = join(home, "pylond-used.sock")
    const secondary = await start(idle, join(root, "idle"))
    const used = await start(inUse, join(root, "used"))
    const turn = await cli(["--daemon-socket", inUse, "exec", "--jsonl", "!print('fixture')"])
    const sid = JSON.parse(turn.out.split("\n")[0]!).session_id
    expect((await json(["--daemon-socket", inUse, "status", sid])).session_id).toBe(sid)
    expect(await json(["--daemon-socket", socket, "status"])).toHaveLength(1)
    expect(await json(["--daemon-socket", inUse, "status"])).toMatchObject([{ pid: used.pid, sessionCount: 1 }])
    const report = await json(["doctor", "--fix"])
    expect(report.reaped).toMatchObject([{ socketPath: idle }])
    expect(report.skipped).toHaveLength(2)
    expect(await secondary.exited).toBe(0)
    expect(used.exitCode).toBeNull()
    expect(primary.exitCode).toBeNull()
  })
}, 30_000)

test("shutdown escalates only for a verified suspended daemon", async () => {
  await isolated(async ({ socket, start, json }) => {
    const proc = await start()
    process.kill(proc.pid, "SIGSTOP")
    expect(await json(["shutdown", "--force"])).toMatchObject({
      stopped: [{ socketPath: socket, action: "force-stopped background service" }], failed: [],
    })
    await proc.exited
    expect(proc.signalCode).toBe("SIGKILL")
    expect(existsSync(socket)).toBeFalse()
    expect(existsSync(socket + ".pid")).toBeFalse()
  })
}, 30_000)

test("incident reads rotations, maps workers, filters UTC windows and sessions, groups anomalies and recovery", async () => {
  await isolated(async ({ home, socket, cli }) => {
    expect((await cli(["incident"])).out).toContain("No daemon logs found")
    const logs = join(home, "logs")
    mkdirSync(logs)
    const row = (time: string, msg: string, extra = {}) => JSON.stringify({ ts: "2026-09-10T" + time + "Z", msg, ...extra })
    const worker = "5b1d3aeb91ee"
    const id = "2339fb7da605"
    const fail = "Failed to catch up client example for " + id + ": Error: Timed out waiting for daemon worker response to attach"
    writeFileSync(join(logs, "agent.jsonl.old"), [
      row("19:40:00", "Prime Agent daemon listening on /tmp/worker-a-" + worker + ".sock", { pid: 777, socketPath: "/tmp/worker-a-" + worker + ".sock" }),
      row("20:01:01", fail), row("20:01:06", fail),
    ].join("\n"))
    writeFileSync(join(logs, "agent.jsonl"), [
      row("20:02:00", "provider stream failure", { pid: 777, kind: "rate_limit", status: 429 }),
      row("20:04:00", fail), row("20:15:00", fail),
      row("20:16:00", "Recovered worker " + worker + " without replaying uncertain operations: start, start, retry"),
      row("20:22:00", "Supervisor command attach failed: outside window"), "{",
    ].join("\n"))
    const args = ["incident", "--since=2026-09-10T20:00", "--until", "2026-09-11T04:20:00+08:00"]
    const text = (await cli(args)).out
    expect(text).toContain("Pylon incident timeline")
    expect(text).toContain("1 unreadable skipped")
    expect(text).toContain("provider stream failure (rate_limit 429) for worker " + worker)
    expect(text).toContain("4 command timeouts")
    expect(text).toContain("3 warnings/errors")
    expect(text).toContain("11m event gap")
    expect(text).toContain("(x4, until 09-10 20:15:00)")
    expect(text).toContain("3 uncertain operations not replayed")
    expect(text).not.toContain("outside window")
    const filtered = (await cli([...args, "--session=2339fb"])).out
    expect(filtered).toContain("Session filter: 2339fb")
    expect(filtered).not.toContain(worker)
    expect((await cli([...args, "--session", "absent"])).out).toContain('reference session "absent"')
    for (const bad of [["--since", "2026-02-30"], ["--until", "2025-01-02", "--since", "2025-01-03"], ["--session="], ["--other"]]) {
      expect((await cli(["incident", ...bad], 1)).err).not.toBeEmpty()
    }
    expect(existsSync(socket)).toBeFalse()
  })
}, 20_000)

test("incident supports daemon text logs and native Pylon turn outcomes without including prompts", async () => {
  await isolated(async ({ home, cli }) => {
    const log = join(home, "pylond.log")
    const args = ["incident", "--since", "2026-09-10", "--until", "2026-09-11"]
    writeFileSync(log, "[2026-09-10T20:01:00Z] supervisor: Recovered worker worker-42\n")
    expect((await cli(args)).out).toContain("worker worker-42 recovered")
    writeFileSync(log, "")
    mkdirSync(join(home, "sessions"))
    const at = Date.parse("2026-09-10T20:01:00Z")
    writeFileSync(join(home, "sessions", "chat-1.jsonl"), [
      { type: "event", ts_ms: at, event: "user.message", payload: { text: "private question" } },
      { type: "event", ts_ms: at, event: "error", payload: { message: "Authorization: Bearer secret" } },
      { type: "event", ts_ms: at, event: "turn.outcome", payload: { outcome: "failed" } },
    ].map(x => JSON.stringify(x)).join("\n"))
    const result = (await cli([...args, "--session", "chat"])).out
    expect(result).toContain("session chat-1: turn failed")
    expect(result).not.toContain("private question")
    expect(result).not.toContain("secret")
  })
}, 15_000)

test("doctor, status and daemon restart detect and recover an orphaned pylond holding pylond.lock", async () => {
  await isolated(async ({ home, socket, start, cli, json }) => {
    const proc = await start()
    expect(readFileSync(join(home, "pylond.lock"), "utf8").trim()).toBe(String(proc.pid))
    rmSync(socket)
    rmSync(socket + ".pid")
    expect(await json(["status"])).toMatchObject([{
      socketPath: socket, pid: proc.pid, pidSource: "lock", status: "unreachable", isDefault: true,
    }])
    expect((await json(["daemon", "status"], 1)).status).toBe("unreachable")
    const doc = await cli(["doctor"], 1)
    expect(doc.err).toContain("pylond.lock")
    expect(doc.err).toContain("unreachable")
    expect(doc.out).not.toContain("status: ok")
    await cli(["daemon", "restart"])
    expect(await proc.exited).toBe(0)
    const rows = await json(["status"])
    expect(rows).toMatchObject([{ socketPath: socket, status: "current", isDefault: true }])
    expect(rows[0].pid).not.toBe(proc.pid)
    await json(["shutdown", "--force"])
  })
}, 30_000)

test("doctor and daemon restart report actionable lock diagnostics when lock file has no PID", async () => {
  await isolated(async ({ home, cli }) => {
    const lockPath = join(home, "pylond.lock")
    const holder = Bun.spawn([
      "python3", "-c",
      "import fcntl, os, sys, time; fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600); fcntl.flock(fd, fcntl.LOCK_EX); print('locked', flush=True); time.sleep(30)",
      lockPath,
    ], { stdin: "ignore", stdout: "pipe", stderr: "pipe" })
    try {
      const reader = holder.stdout.getReader()
      const first = await reader.read()
      reader.releaseLock()
      expect(Buffer.from(first.value ?? []).toString()).toContain("locked")
      const doc = await cli(["doctor"], 1)
      expect(doc.err).toContain(lockPath)
      expect(doc.err).toContain("lsof")
      expect(doc.out).not.toContain("status: ok")
      const restart = await cli(["daemon", "restart"], 1)
      expect(restart.err).toContain(lockPath)
      expect(restart.err).toContain("lsof")
    } finally {
      holder.kill("SIGKILL")
      await holder.exited
    }
  })
}, 30_000)
