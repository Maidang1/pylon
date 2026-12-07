import { existsSync, readFileSync, statSync, unlinkSync } from "node:fs"
import { homedir } from "node:os"
import { basename, dirname, join, resolve } from "node:path"
import { ensureEmbeddedRuntime, getEmbeddedRuntimePaths } from "./embedded-runtime"
import type { ApprovalDecision, DaemonEnvelope, PermissionMode, SkillVisibility, SkillVisibilityScope } from "./protocol"

export type ConnectionState = "connecting" | "connected" | "reconnecting" | "disconnected"

export interface DaemonClientOptions {
  socketPath?: string
  homeDir?: string
  workspace?: string
  daemonBin?: string
  pythonScript?: string
  autoSpawn?: boolean
  restartStale?: boolean
  onEvent?: (ev: DaemonEnvelope) => void
  onStateChange?: (state: ConnectionState) => void
}

export class DaemonClient {
  readonly socketPath: string
  readonly homeDir: string
  readonly workspace: string
  readonly daemonBin: string
  readonly pythonScript: string
  private readonly useEmbeddedRuntime: boolean
  private readonly selectWorkspace: boolean
  private readonly restartStale: boolean
  supportsSessionTrace = false
  private readonly autoSpawn: boolean

  private socket: Bun.Socket<undefined> | null = null
  private unsent: Buffer[] = []
  private recvBuf = ""
  private state: ConnectionState = "disconnected"
  private disposed = false
  private spawnedDaemon = false
  private reconnectAttempt = 0
  private onEvent?: (ev: DaemonEnvelope) => void
  private onStateChange?: (state: ConnectionState) => void
  private waiters = new Set<{ receive: (ev: DaemonEnvelope) => void; disconnect: () => void }>()

  constructor(opts: DaemonClientOptions = {}) {
    const home = opts.homeDir ?? process.env.PYLON_HOME ?? join(homedir(), ".pylon")
    const embedded = opts.daemonBin === undefined && opts.pythonScript === undefined ? getEmbeddedRuntimePaths(home) : null
    this.homeDir = home
    this.socketPath = opts.socketPath ?? process.env.PYLON_SOCK ?? join(home, "pylond.sock")
    this.workspace = resolve(opts.workspace ?? process.cwd())
    this.useEmbeddedRuntime = embedded !== null
    this.daemonBin =
      opts.daemonBin ?? embedded?.daemonBin ?? resolve(import.meta.dir, "../../zig/zig-out/bin/pylond")
    this.pythonScript =
      opts.pythonScript ?? embedded?.pythonScript ?? resolve(import.meta.dir, "../../python/ptc_worker/runtime.py")
    this.restartStale = opts.restartStale ?? true
    this.autoSpawn = opts.autoSpawn ?? true
    this.selectWorkspace = this.autoSpawn || opts.workspace !== undefined
    this.onEvent = opts.onEvent
    this.onStateChange = opts.onStateChange
  }

  getConnectionState(): ConnectionState {
    return this.state
  }

  private setState(next: ConnectionState): void {
    if (this.state !== next) {
      this.state = next
      this.onStateChange?.(next)
    }
  }

  private async restartStaleDaemonIfNeeded(): Promise<void> {
    if (!this.autoSpawn) return
    let binStat
    let sockStat
    try {
      binStat = statSync(this.daemonBin)
      sockStat = statSync(this.socketPath)
    } catch {
      return
    }

    const pidPath = `${this.socketPath}.pid`
    let daemonStartedAtMs = sockStat.mtimeMs
    try {
      if (existsSync(pidPath)) {
        daemonStartedAtMs = statSync(pidPath).mtimeMs
      }
    } catch {
      // Fall back to socket mtime
    }

    if (binStat.mtimeMs <= daemonStartedAtMs) return

    try {
      if (existsSync(pidPath)) {
        const pid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10)
        if (Number.isInteger(pid) && pid > 1 && pid !== process.pid) {
          try {
            process.kill(pid, "SIGTERM")
          } catch {
            // Ignore ESRCH / EPERM
          }
          for (let i = 0; i < 10; i++) {
            try {
              process.kill(pid, 0)
              await Bun.sleep(50)
            } catch {
              break
            }
          }
        }
      }
    } catch {
      // Ignore cleanup errors
    }

    try {
      unlinkSync(this.socketPath)
    } catch {}
    try {
      unlinkSync(pidPath)
    } catch {}
    this.spawnedDaemon = false
  }

  async connect(): Promise<void> {
    if (this.disposed) return
    this.setState(this.reconnectAttempt > 0 ? "reconnecting" : "connecting")
    if (this.useEmbeddedRuntime) {
      await ensureEmbeddedRuntime(this.homeDir)
    }
    if (this.restartStale) await this.restartStaleDaemonIfNeeded()

    for (let attempt = 0; attempt < 25; attempt++) {
      if (this.disposed) return
      try {
        await this.openUnixSocket()
      } catch {
        if (attempt === 0 && this.autoSpawn && !this.spawnedDaemon) {
          this.spawnedDaemon = true
          try {
            this.spawnPylond()
          } catch {
            // The connect loop reports an unreachable daemon.
          }
        }
        await Bun.sleep(100)
        continue
      }
      if (this.selectWorkspace) {
        try {
          const ack = this.waitForEvent((ev) => ev.type === "workspace.selected" || ev.type === "error")
          this.send("workspace.select", { path: this.workspace })
          const ev = await ack
          if (ev.type === "error") throw new Error(String(ev.payload.message))
          this.supportsSessionTrace = ev.payload.session_trace === true
        } catch (err) {
          this.close()
          throw err
        }
      }
      this.reconnectAttempt = 0
      this.setState("connected")
      return
    }
    throw new Error(`Failed to connect to pylond at ${this.socketPath}`)
  }

  async restartDaemon(): Promise<void> {
    if (this.useEmbeddedRuntime) await ensureEmbeddedRuntime(this.homeDir)
    if (!existsSync(this.daemonBin)) throw new Error(`Missing daemon binary at ${this.daemonBin}`)
    const pidPath = `${this.socketPath}.pid`
    function readPid(): number | undefined {
      try {
        return Number(readFileSync(pidPath, "utf8").trim())
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code === "ENOENT") return undefined
        throw error
      }
    }
    const pid = readPid()
    if (existsSync(this.socketPath) && pid !== undefined) {
      if (!Number.isSafeInteger(pid) || pid <= 1) throw new Error(`Invalid daemon PID in ${pidPath}`)
      const owner = Bun.spawnSync(["ps", "-p", String(pid), "-o", "comm="])
      if (owner.exitCode === 0) {
        if (basename(owner.stdout.toString().trim()) !== "pylond") throw new Error(`PID ${pid} is not pylond`)
        process.kill(pid, "SIGTERM")
        const deadline = Date.now() + 10000
        while (readPid() === pid) {
          if (Date.now() >= deadline) throw new Error(`Timed out stopping pylond (PID ${pid})`)
          await Bun.sleep(50)
        }
      }
    }
    const started = this.spawnPylond()
    const deadline = Date.now() + 5000
    while (readPid() !== started.pid) {
      if (started.exitCode !== null) throw new Error(`pylond exited during startup (exit ${started.exitCode})`)
      if (Date.now() >= deadline) throw new Error("Timed out starting the updated pylond")
      await Bun.sleep(50)
    }
    await this.connect()
  }

  private spawnPylond() {
    const proc = Bun.spawn(
      [
        this.daemonBin,
        "--socket",
        this.socketPath,
        "--home",
        this.homeDir,
        "--python-script",
        this.pythonScript,
        "--workspace",
        this.workspace,
      ],
      {
        cwd: this.workspace,
        stdin: "ignore",
        stdout: "ignore",
        stderr: "ignore",
        detached: true,
      },
    )
    proc.unref()
    return proc
  }

  private async openUnixSocket(): Promise<void> {
    this.recvBuf = ""
    const decoder = new TextDecoder()
    const self = this
    const sock = await Bun.connect({
      unix: this.socketPath,
      socket: {
        data(_socket, data) {
          self.handleChunk(decoder.decode(data, { stream: true }))
        },
        drain(socket) {
          self.flushWrites(socket)
        },
        close() {
          for (const waiter of self.waiters) waiter.disconnect()
          self.unsent = []
          self.socket = null
          if (!self.disposed) {
            self.scheduleReconnect()
          }
        },
        error() {
          // Close handler will trigger reconnect
        },
      },
    })
    this.socket = sock
  }

  private scheduleReconnect(): void {
    if (this.disposed) return
    this.reconnectAttempt += 1
    this.spawnedDaemon = false
    this.setState("reconnecting")
    setTimeout(() => {
      if (this.disposed || this.socket) return
      void this.connect().catch(() => {
        if (!this.disposed) this.scheduleReconnect()
      })
    }, Math.min(1500, 200 * this.reconnectAttempt))
  }

  private handleChunk(chunk: string): void {
    this.recvBuf += chunk
    while (true) {
      const nl = this.recvBuf.indexOf("\n")
      if (nl === -1) break
      const line = this.recvBuf.slice(0, nl).trim()
      this.recvBuf = this.recvBuf.slice(nl + 1)
      if (!line) continue
      try {
        const parsed = JSON.parse(line) as DaemonEnvelope
        this.dispatchEvent(parsed)
      } catch {
        // Ignore malformed frame
      }
    }
  }

  private dispatchEvent(ev: DaemonEnvelope): void {
    if (ev.type !== "workspace.selected" || this.state === "connected") this.onEvent?.(ev)
    for (const waiter of this.waiters) waiter.receive(ev)
  }

  send(type: string, payload: Record<string, unknown> = {}): void {
    if (!this.socket) {
      throw new Error("Daemon socket not connected")
    }
    const line = JSON.stringify({ type, payload }) + "\n"
    this.unsent.push(Buffer.from(line))
    this.flushWrites(this.socket)
  }

  private flushWrites(socket: Bun.Socket<undefined>): void {
    while (this.unsent.length) {
      const frame = this.unsent[0]!
      const written = socket.write(frame)
      if (written < frame.length) {
        this.unsent[0] = frame.subarray(Math.max(written, 0))
        return
      }
      this.unsent.shift()
    }
  }

  waitForEvent<T = Record<string, any>>(
    predicate: (ev: DaemonEnvelope) => boolean,
    timeoutMs: number | null = 5000,
  ): Promise<DaemonEnvelope<T>> {
    return new Promise((resolvePromise, rejectPromise) => {
      const cleanup = () => {
        if (timer) clearTimeout(timer)
        this.waiters.delete(waiter)
      }
      const waiter = {
        receive: (ev: DaemonEnvelope) => {
          if (!predicate(ev)) return
          cleanup()
          resolvePromise(ev as DaemonEnvelope<T>)
        },
        disconnect: () => {
          cleanup()
          rejectPromise(new Error("Daemon disconnected while waiting for a reply"))
        },
      }
      const timer = timeoutMs === null ? null : setTimeout(() => {
        cleanup()
        rejectPromise(new Error(`Timed out waiting for daemon event after ${timeoutMs}ms`))
      }, timeoutMs)
      this.waiters.add(waiter)
    })
  }

  createSession(title: string, sessionId?: string): void {
    this.send("session.create", sessionId ? { title, session_id: sessionId } : { title })
  }

  attachSession(sessionId = "latest"): void {
    this.send("session.attach", { session_id: sessionId })
  }

  listSessions(query = "", scope: "workspace" | "all" = "workspace"): void {
    this.send("session.list", { query, scope })
  }

  /** Undoes the newest turn, or every turn back to `turnId` (/rewind). */
  undo(turnId?: number, restoreFiles = true): void {
    this.send("session.undo", turnId ? { turn_id: turnId, restore_files: restoreFiles } : { restore_files: restoreFiles })
  }

  redo(): void {
    this.send("session.redo", {})
  }

  listTurns(): void {
    this.send("turn.list", {})
  }

  submitPrompt(text: string, images: string[] = []): void {
    this.send("prompt.submit", images.length ? { text, images } : { text })
  }

  execShell(command: string): void {
    this.send("shell.exec", { command })
  }

  setMode(mode: PermissionMode): void {
    this.send("mode.set", { mode })
  }

  resolveApproval(callId: string, decision: ApprovalDecision, feedback?: string): void {
    this.send("approval.resolve", { call_id: callId, decision, feedback })
  }

  requestVars(): void {
    this.send("vars.request", {})
  }

  listBgTasks(): void {
    this.send("bg.list", {})
  }

  killBgTask(taskId: string): void {
    this.send("bg.kill", { task_id: taskId })
  }

  runCompact(): void {
    this.send("compact.run", {})
  }

  runRefine(): void {
    this.send("refine.run", {})
  }

  applyRefine(proposalId: string): void {
    this.send("refine.apply", { id: proposalId })
  }

  skillsList(): void {
    this.send("skills.list", {})
  }

  skillsSetVisibility(
    name: string,
    visibility: SkillVisibility,
    scope: SkillVisibilityScope = "session",
  ): void {
    this.send("skills.set_visibility", { name, visibility, scope })
  }

  skillInvoke(name: string, args = ""): void {
    this.send("skill.invoke", { name, args })
  }

  mcpList(): void {
    this.send("mcp.list", {})
  }

  mcpSetEnabled(server: string, enabled: boolean): void {
    this.send("mcp.set_enabled", { server, enabled })
  }

  mcpReconnect(server: string): void {
    this.send("mcp.reconnect", { server })
  }

  mcpTrust(server: string, decision: "allow" | "reject"): void {
    this.send("mcp.trust", { server, decision })
  }

  getConfig(): void {
    this.send("config.get", {})
  }

  listModels(query: { request_id: string; provider?: "responses" | "anthropic"; base_url?: string; api_key?: string }): void {
    this.send("config.models.list", query)
  }

  setConfig(cfg: { base_url?: string; api_key?: string; model?: string; reasoning_effort?: string; provider?: "responses" | "anthropic"; service_tier?: string }): void {
    this.send("config.set", cfg)
  }

  interruptStream(): void {
    this.send("stream.interrupt", {})
  }

  close(): void {
    this.disposed = true
    this.setState("disconnected")
    this.socket?.end()
    this.socket = null
  }
}

export { dirname }
