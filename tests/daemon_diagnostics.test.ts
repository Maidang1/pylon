import { afterEach, beforeEach, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs"
import { createServer } from "node:net"
import { dirname, join, resolve } from "node:path"
import { describeRelease } from "../src/client/release-check"
import { withSessionDaemon } from "./fixtures/session-daemon"

const entry = resolve(import.meta.dir, "../src/index.tsx")
let dir: string
let home: string
let socket: string
let env: NodeJS.ProcessEnv

beforeEach(() => {
  dir = mkdtempSync("/tmp/pylon-diag-")
  home = join(dir, "home")
  socket = join(dir, "custom.sock")
  env = { ...process.env, PATH: dir + ":" + process.env.PATH, PYLON_HOME: home, PYLON_SOCK: socket, MOCK_NPM_EXIT: "0" }
  delete env.PYLON_DAEMON_LOG
})

afterEach(() => rmSync(dir, { recursive: true, force: true }))

async function cli(...args: string[]) {
  const child = Bun.spawn([process.execPath, entry, ...args], { cwd: dir, env, stdout: "pipe", stderr: "pipe" })
  const [status, stdout, stderr] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()])
  return { status, stdout, stderr }
}

function mockNpm() {
  writeFileSync(join(dir, "npm"), `#!/bin/sh
printf '%s\\n' "$*" >> "$PYLON_SOCK.calls"
case "$*" in
  'view @madinah/pylon-agent@latest version --json') printf '%s\\n' '"1.10.0"'; exit "$MOCK_NPM_EXIT" ;;
  *) exit 77 ;;
esac
`, { mode: 0o755 })
}

test("update --check queries only npm latest; lookup failure never falls through to install", async () => {
  mockNpm()
  const first = await cli("update", "--check")
  expect(first.status).toBe(0)
  expect(first.stdout).toContain("npm latest: 1.10.0")
  env.MOCK_NPM_EXIT = "4"
  const failed = await cli("update", "--check")
  expect(failed.status).toBe(1)
  expect(failed.stderr).toContain("exit 4")
  expect(readFileSync(socket + ".calls", "utf8").trim().split("\n")).toEqual(Array(2).fill("view @madinah/pylon-agent@latest version --json"))
  expect(existsSync(home)).toBe(false)
})

test("unknown or extra flags are rejected before npm, restart or any other daemon access", async () => {
  mockNpm()
  for (const args of [
    ["update", "--chek"], ["update", "--check", "--force"], ["update", "--nightly"], ["update", "latest"],
    ["daemon", "restart", "--check"], ["daemon", "status", "--start"], ["daemon", "logs", "--lines", "-1"],
  ]) {
    const result = await cli(...args)
    expect(result.status).toBe(1)
    expect(result.stderr).toContain("Usage:")
  }
  expect(existsSync(socket + ".calls")).toBe(false)
  expect(existsSync(socket)).toBe(false)
  expect(existsSync(home)).toBe(false)
})

test("release comparisons use semver and distinguish local builds", () => {
  expect(describeRelease("v1.9.0", "1.10.0")).toBe("Update available")
  expect(describeRelease("1.10.0+build.1", "1.10.0")).toBe("Up to date")
  expect(describeRelease("2.0.0", "1.10.0")).toContain("ahead")
  for (const value of ["dev", "c8899bf", "v1.10.0-7-gabc123-dirty"]) expect(describeRelease(value, "1.10.0")).toContain("development")
})

test("status diagnoses stopped, invalid and recycled PID states without touching files", async () => {
  const stopped = await cli("daemon", "status", "--json")
  expect(stopped.status).toBe(1)
  expect(JSON.parse(stopped.stdout)).toMatchObject({ status: "stopped", process: { state: "missing" } })
  for (const [pid, state] of [["123oops", "invalid"], [String(process.pid), "other"]]) {
    writeFileSync(socket + ".pid", pid!)
    const result = await cli("daemon", "status", "--json")
    expect(result.status).toBe(1)
    expect(JSON.parse(result.stdout)).toMatchObject({ status: "unreachable", process: { state } })
    expect(readFileSync(socket + ".pid", "utf8")).toBe(pid!)
  }
  expect(existsSync(socket)).toBe(false)
  expect(existsSync(home)).toBe(false)
})

test("status issues only config.get and keeps the response payload private", async () => {
  const requests: unknown[] = []
  const server = createServer(conn => {
    let buf = ""
    conn.on("data", chunk => {
      buf += chunk
      if (!buf.includes("\n")) return
      requests.push(JSON.parse(buf))
      conn.end('{"type":"config.snapshot","payload":{"model":"PRIVATE_SETTINGS"}}\n')
    })
  })
  await new Promise<void>(ready => server.listen(socket, ready))
  try {
    const result = await cli("daemon", "status", "--json")
    expect(result.status).toBe(0)
    expect(JSON.parse(result.stdout)).toMatchObject({ status: "running", socket: { path: socket, reachable: true }, process: { state: "missing" } })
    expect(result.stdout).not.toContain("PRIVATE_SETTINGS")
    expect(requests).toEqual([{ type: "config.get", payload: {} }])
    expect(existsSync(home)).toBe(false)
  } finally { await new Promise<void>(done => server.close(() => done())) }
})

test("logs honors hot-reload paths, tail length and missing-file diagnostics", async () => {
  const missing = await cli("daemon", "logs")
  expect(missing.status).toBe(1)
  expect(missing.stderr).toContain(join(home, "pylond.log"))
  expect(existsSync(home)).toBe(false)
  mkdirSync(home)
  writeFileSync(join(home, "pylond.log"), Array.from({ length: 102 }, (_, i) => String(i)).join("\n") + "\n")
  expect((await cli("daemon", "logs")).stdout.split("\n")[0]).toBe("2")
  env.PYLON_DAEMON_LOG = join(dir, "custom daemon.log")
  writeFileSync(env.PYLON_DAEMON_LOG, "one\ntwo\nthree\n")
  expect(await cli("daemon", "logs", "--lines", "2")).toMatchObject({ status: 0, stdout: "two\nthree\n" })
})

test("an existing pylond responds without creating sessions or restarting", async () => {
  await withSessionDaemon(async f => {
    await f.connect()
    const path = join(dirname(f.home), "daemon.sock")
    env.PYLON_SOCK = path
    env.PYLON_HOME = f.home
    const readSessions = () => readdirSync(join(f.home, "sessions")).sort()
    const sessions = readSessions()
    const pid = readFileSync(path + ".pid", "utf8")
    const result = await cli("daemon", "status", "--json")
    expect(result.status).toBe(0)
    expect(JSON.parse(result.stdout)).toMatchObject({
      status: "running", socket: { reachable: true }, process: { state: "pylond", pid: Number(pid) },
    })
    expect(readSessions()).toEqual(sessions)
    expect(readFileSync(path + ".pid", "utf8")).toBe(pid)
  })
})
