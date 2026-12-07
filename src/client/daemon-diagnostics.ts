import { readFileSync, statSync } from "node:fs"
import { Socket } from "node:net"
import { homedir } from "node:os"
import { basename, join, resolve } from "node:path"

const home = () => process.env.PYLON_HOME ?? join(homedir(), ".pylon")
const logPath = () => resolve(process.env.PYLON_DAEMON_LOG ?? join(home(), "pylond.log"))

/** config.get is daemon-scoped and works without attaching or creating a session. */
function probeSocket(path: string): Promise<{ reachable: boolean; detail: string }> {
  return new Promise(resolveProbe => {
    const socket = new Socket()
    let text = ""
    function finish(reachable: boolean, detail: string) {
      clearTimeout(timer)
      socket.destroy()
      resolveProbe({ reachable, detail })
    }
    const timer = setTimeout(() => finish(false, "Timed out waiting for pylond"), 1500)
    socket.setEncoding("utf8")
    socket.on("connect", () => socket.write('{"type":"config.get","payload":{}}\n'))
    socket.on("data", chunk => {
      text += chunk
      let end: number
      while ((end = text.indexOf("\n")) >= 0) {
        try {
          const frame = JSON.parse(text.slice(0, end))
          if (frame.type === "config.snapshot") return finish(true, "pylond responded")
          if (frame.type === "error") return finish(false, "pylond rejected config.get")
        } catch { return finish(false, "Invalid pylond response") }
        text = text.slice(end + 1)
      }
    })
    socket.on("error", (error: NodeJS.ErrnoException) => finish(false, error.code ?? error.message))
    socket.on("close", () => finish(false, "Socket closed without a response"))
    socket.connect(path)
  })
}

function inspectPid(path: string) {
  let raw: string
  try {
    raw = readFileSync(path, "utf8").trim()
  } catch (error) {
    const code = (error as NodeJS.ErrnoException).code
    return { state: code === "ENOENT" ? "missing" : "unavailable", detail: code, pid: null }
  }
  const pid = Number(raw)
  if (!/^\d+$/.test(raw) || !Number.isSafeInteger(pid) || pid <= 1 || pid > 2147483647) {
    return { state: "invalid", pid: null }
  }
  try {
    const ps = Bun.spawnSync(["ps", "-p", String(pid), "-o", "etime=", "-o", "comm="], { stdout: "pipe", stderr: "pipe" })
    if (ps.exitCode !== 0) return { state: ps.exitCode === 1 && !ps.stderr.length ? "stale" : "unavailable", pid }
    const match = /^(\S+)\s+(.+)$/.exec(ps.stdout.toString().trim())
    if (!match) return { state: "unavailable", pid }
    const [, elapsed, command] = match
    return { state: basename(command!) === "pylond" ? "pylond" : "other", pid, elapsed, command }
  } catch (error) {
    return { state: "unavailable", pid, detail: (error as Error).message }
  }
}

export async function daemonStatus(args: string[]): Promise<number> {
  if (args.length && !(args.length === 1 && args[0] === "--json")) throw new Error("Usage: pylon-agent daemon status [--json]")
  const path = process.env.PYLON_SOCK ?? join(home(), "pylond.sock")
  const pidPath = path + ".pid"
  const processInfo = inspectPid(pidPath)
  const socket = await probeSocket(path)
  const absent = socket.detail === "ENOENT" && processInfo.state === "missing"
  const status = socket.reachable ? "running" : absent ? "stopped" : "unreachable"
  const log = logPath()
  if (args.length) {
    console.log(JSON.stringify({ status, socket: { path, ...socket }, pid_file: pidPath, process: processInfo, log_path: log }))
  } else {
    console.log(`daemon: ${status}\nsocket: ${path} (${socket.detail})\npid file: ${pidPath}`)
    console.log(`process: ${processInfo.state}${processInfo.pid ? " · PID " + processInfo.pid : ""}${processInfo.command ? " · " + processInfo.command + " · elapsed " + processInfo.elapsed : ""}`)
    console.log(`log path: ${log}`)
  }
  return socket.reachable ? 0 : 1
}

export function daemonLogs(args: string[]): number {
  const n = args[1] ?? "100"
  if (args.length && (args.length !== 2 || args[0] !== "--lines" || !/^\d+$/.test(n) || Number(n) < 1 || !Number.isSafeInteger(Number(n)))) {
    throw new Error("Usage: pylon-agent daemon logs [--lines N]")
  }
  const path = logPath()
  const stat = statSync(path, { throwIfNoEntry: false })
  if (!stat) throw new Error(`No daemon log at ${path}. Hot reload writes this log; the detached CLI launcher discards daemon output.`)
  if (!stat.isFile()) throw new Error(`Daemon log is not a regular file: ${path}`)
  return Bun.spawnSync(["tail", "-n", n, path], { stdio: ["ignore", "inherit", "inherit"] }).exitCode
}
