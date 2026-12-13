import { spawn } from "node:child_process"
import { existsSync, mkdirSync, readFileSync, symlinkSync } from "node:fs"
import { join, resolve } from "node:path"
import { createInterface } from "node:readline"
import { type Fixture, isolatedEnv } from "./fixture"
import { type Agent, type Event, Metrics } from "./metrics"
import { mockResponses, smokeCell } from "./mock"
import { prompt } from "./tasks"

export interface RunOptions {
  agent: Agent
  timeoutMs: number
  smoke: boolean
  model?: string
}

export const pylonBinary = resolve(process.env.PYLON_CLI_BINARY ?? join(import.meta.dir, "../zig/zig-out/bin/pylon-agent"))

async function stopDaemon(socket: string) {
  const path = socket + ".pid"
  if (!existsSync(path)) return
  const pid = Number(readFileSync(path, "utf8").trim())
  if (!Number.isSafeInteger(pid) || pid <= 1) throw new Error("Invalid eval daemon PID")
  try {
    process.kill(pid, "SIGTERM")
    for (let i = 0; i < 100 && existsSync(path); i++) await Bun.sleep(25)
    if (existsSync(path)) process.kill(pid, "SIGKILL")
  } catch (err: any) {
    if (err.code !== "ESRCH") throw err
  }
}

export async function runAgent(f: Fixture, options: RunOptions) {
  const { agent, timeoutMs, smoke, model } = options
  const pylon = agent === "pylon"
  if (smoke && (!pylon || f.task.id !== "typescript-fix")) throw new Error("Smoke requires Pylon and typescript-fix")
  const env = isolatedEnv(f.home)
  const socket = join(f.root, "d.sock")
  const metrics = new Metrics()
  const text = prompt(f.task)
  const endpoint = !pylon && process.env.CODEX_BASE_URL
  const provider: string[] = []
  if (endpoint) {
    const url = new URL(endpoint)
    if (!["http:", "https:"].includes(url.protocol) || url.username || url.password || url.search || url.hash) {
      throw new Error("CODEX_BASE_URL must be an HTTP API root without credentials or query parameters")
    }
    provider.push("-c", 'model_provider="eval"', "-c", 'model_providers.eval.name="Eval"',
      "-c", 'model_providers.eval.wire_api="responses"', "-c", 'model_providers.eval.env_key="CODEX_API_KEY"',
      "-c", "model_providers.eval.base_url=" + JSON.stringify(url.href.replace(/\/$/, "")))
  }
  const cmd = pylon ? [pylonBinary, "rpc"] : [
    Bun.which("codex")!, "exec", "--json", "--ephemeral", "--ignore-user-config",
    ...provider, "--sandbox", "workspace-write", "-c", 'approval_policy="never"', ...(model ? ["--model", model] : []), "-",
  ]
  if (pylon) {
    const python = Bun.which("python3.12") ?? Bun.which("python3")
    if (!python || !Bun.spawnSync([python, "-I", "-c", "import sys; sys.exit(sys.version_info[:2] != (3, 12))"], { env }).success)
      throw new Error("Python 3.12 required")
    const bin = join(f.home, "bin")
    mkdirSync(bin)
    symlinkSync(python, join(bin, "python3"))
    env.PATH = bin + ":" + env.PATH
    env.PYLON_HOME = join(f.home, ".pylon")
    env.PYLON_SOCK = socket
    env.PYLON_PROVIDER = "responses"
    mkdirSync(env.PYLON_HOME)
  } else {
    env.CODEX_HOME = join(f.home, ".codex")
    mkdirSync(env.CODEX_HOME, { recursive: true, mode: 0o700 })
    env.CODEX_API_KEY = process.env.CODEX_API_KEY
    metrics.model = model ?? null
  }
  const mock = smoke ? mockResponses() : null
  if (pylon) {
    env.OPENAI_API_KEY = mock ? "local-eval" : process.env.OPENAI_API_KEY
    env.OPENAI_BASE_URL = mock?.baseUrl ?? process.env.OPENAI_BASE_URL ?? "https://api.openai.com/v1"
    if (mock || model) env.OPENAI_MODEL = mock ? "offline-smoke" : model
  }
  const start = performance.now()
  let timedOut = false
  let stderr = ""
  let code: number | null = null
  let failure: string | null = null
  let timer: ReturnType<typeof setTimeout> | undefined
  try {
    const proc = spawn(cmd[0]!, cmd.slice(1), { cwd: f.workspace, env, detached: true, stdio: "pipe" })
    const closed = new Promise<number | null>(resolve => {
      proc.on("error", err => { failure = err.message })
      proc.once("close", resolve)
    })
    const kill = () => {
      if (!proc.pid) return
      try { process.kill(-proc.pid, "SIGKILL") } catch { proc.kill("SIGKILL") }
    }
    timer = setTimeout(() => { timedOut = true; kill() }, timeoutMs)
    proc.stderr.on("data", data => { stderr = (stderr + data).slice(-1500) })
    proc.stdin.on("error", err => { failure ??= err.message })
    const send = (type: string, payload: object) => proc.stdin.write(JSON.stringify({ type, payload }) + "\n")
    let submitted = false
    createInterface({ input: proc.stdout }).on("line", line => {
      try {
        const event: Event = JSON.parse(line)
        metrics.observe(event)
        if (!pylon) return
        const p = event.payload ?? {}
        switch (event.type) {
          case "session.snapshot":
            if (submitted) break
            if (!smoke && p.sandbox === "unavailable") throw new Error("Pylon workspace sandbox unavailable")
            send("mode.set", { mode: "auto_edit" })
            break
          case "mode.changed":
            if (submitted) break
            if (p.mode !== "auto_edit") throw new Error("Failed to set auto_edit")
            submitted = true
            send("prompt.submit", { text })
            break
          case "question.request":
            send("question.resolve", { call_id: p.call_id, answer: null })
            break
          case "approval.request":
            // CI may lack a sandbox. Only the exact hard-coded smoke edit can be approved.
            const allow = smoke && p.kind === "ptc.exec" && p.command === smokeCell
            send("approval.resolve", { call_id: p.call_id, decision: allow ? "allow" : "reject" })
            break
          case "error":
            if (event.seq !== 0) break
            proc.stdin.end()
            break
          case "turn.finished":
            proc.stdin.end()
            break
        }
      } catch (err) {
        failure ??= String(err)
        kill()
      }
    })
    if (pylon) send("session.create", { title: "Eval " + f.task.id })
    else proc.stdin.end(text)
    code = await closed
  } finally {
    clearTimeout(timer)
    mock?.close()
    if (pylon) await stopDaemon(socket)
  }
  const completed = !timedOut && !failure && code === 0 && metrics.outcome === "completed"
  const error = completed ? null : timedOut ? "Agent timed out" : failure || metrics.error || stderr.trim() || "Incomplete turn"
  const secret = env.OPENAI_API_KEY ?? env.CODEX_API_KEY
  const redact = (s: string) => secret ? s.replaceAll(secret, "[redacted]") : s
  const data = metrics.report()
  return {
    ...data, final: redact(data.final), completed, exitCode: code, timedOut,
    error: error && redact(error), wallMs: Math.round(performance.now() - start),
  }
}
