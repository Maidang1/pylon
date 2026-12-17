import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

const REPO_ROOT = resolve(import.meta.dir, "..")
const PYLOND_BIN = resolve(REPO_ROOT, "zig/zig-out/bin/pylond")
const PYTHON_SCRIPT = resolve(REPO_ROOT, "python/ptc_worker/runtime.py")
const T = 60_000

type Item = Record<string, any>
let callSeq = 0

function sse(events: unknown[], delayMs = 0): Response {
  const enc = new TextEncoder()
  return new Response(new ReadableStream({
    async start(ctrl) {
      try {
        for (const ev of events) {
          ctrl.enqueue(enc.encode(`data: ${JSON.stringify(ev)}\n\n`))
          if (delayMs) await Bun.sleep(delayMs)
        }
        ctrl.close()
      } catch {
        // The daemon went away.
      }
    },
  }), { headers: { "content-type": "text/event-stream" } })
}

const completed = { type: "response.completed", response: { usage: { input_tokens: 5, output_tokens: 5 } } }

function text(value: string, delayMs = 0): Response {
  const parts = value.match(/.{1,8}/gs) ?? [""]
  return sse([...parts.map(delta => ({ type: "response.output_text.delta", delta })), completed], delayMs)
}

function run(code: string): Response {
  const id = ++callSeq
  const item = { type: "function_call", id: `fc_${id}`, call_id: `call_${id}`, name: "python_repl", arguments: JSON.stringify({ code }) }
  return sse([{ type: "response.output_item.added", item }, { type: "response.output_item.done", item }, completed])
}

function respond(body: any): Response {
  const input: Item[] = body.input ?? []
  const last = input[input.length - 1] ?? {}
  if (last.type === "function_call_output") return text(`DONE: ${String(last.output).trim()}`)
  const content = String(last.content ?? "")
  if (content.startsWith("RUN:")) return run(content.slice(4).trim())
  if (content === "SLOW") return text("slow answer ".repeat(10), 150)
  return text(`echo: ${content}`)
}

/** Parent PID of a process, or undefined once it is gone. */
function parentOf(pid: number): number | undefined {
  const out = Bun.spawnSync(["ps", "-o", "ppid=", "-p", String(pid)])
  const value = Number.parseInt(out.stdout.toString().trim(), 10)
  return Number.isFinite(value) ? value : undefined
}

/** Walks up from a kernel process to the worker the supervisor started. */
function workerOf(kernelPid: number, supervisorPid: number): number {
  let pid = kernelPid
  for (let i = 0; i < 8; i++) {
    const parent = parentOf(pid)
    if (parent === undefined) break
    if (parent === supervisorPid) return pid
    pid = parent
  }
  throw new Error(`process ${kernelPid} does not run under pylond ${supervisorPid}`)
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0)
    return true
  } catch {
    return false
  }
}

describe("supervised session workers", () => {
  let tmpRoot = ""
  let homeDir = ""
  let workspace = ""
  let sockPath = ""
  let daemon: ReturnType<typeof Bun.spawn> | null = null
  let mock: ReturnType<typeof Bun.serve> | null = null

  function client(onEvent?: (e: DaemonEnvelope) => void): DaemonClient {
    return new DaemonClient({ socketPath: sockPath, homeDir, workspace, autoSpawn: false, onEvent })
  }

  async function session(id: string, onEvent?: (e: DaemonEnvelope) => void): Promise<DaemonClient> {
    const c = client(onEvent)
    await c.connect()
    const snap = c.waitForEvent(e => e.type === "session.snapshot" && e.session_id === id)
    c.createSession(`Workers ${id}`, id)
    await snap
    return c
  }

  async function kernelPid(c: DaemonClient): Promise<number> {
    const done = c.waitForEvent(e => e.type === "ptc.exec_end", 20_000)
    const idle = c.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
    c.submitPrompt("!import os; print(os.getpid())")
    const ev = await done
    await idle
    expect(ev.payload.ok).toBe(true)
    return Number.parseInt(String(ev.payload.stdout).trim(), 10)
  }

  beforeAll(async () => {
    mock = Bun.serve({ port: 0, fetch: async req => respond(await req.json()) })
    tmpRoot = mkdtempSync(join(tmpdir(), "pylon-sv-"))
    homeDir = join(tmpRoot, "home")
    workspace = join(tmpRoot, "ws")
    sockPath = join(tmpRoot, "d.sock")
    mkdirSync(homeDir, { recursive: true })
    mkdirSync(workspace, { recursive: true })
    daemon = Bun.spawn(
      [PYLOND_BIN, "--socket", sockPath, "--home", homeDir, "--workspace", workspace, "--python-script", PYTHON_SCRIPT],
      { cwd: REPO_ROOT, stdin: "ignore", stdout: "ignore", stderr: "inherit", env: { ...process.env, HOME: tmpRoot, PYLON_SANDBOX: "off", PYLON_WORKER_IDLE_MS: "1500" } },
    )
    const probe = client()
    await probe.connect()
    const cfg = probe.waitForEvent(e => e.type === "config.snapshot")
    probe.setConfig({ base_url: `http://127.0.0.1:${mock.port}/v1`, api_key: "sk-test-1234567890abcd", model: "mock-model" })
    await cfg
    probe.close()
  })

  afterAll(async () => {
    daemon?.kill()
    await daemon?.exited
    mock?.stop(true)
    if (tmpRoot) rmSync(tmpRoot, { recursive: true, force: true })
  })

  test("each root runs in its own worker and survives another worker's crash", async () => {
    const aEvents: DaemonEnvelope[] = []
    const a = await session("sv-alpha", e => aEvents.push(e))
    const b = await session("sv-beta")
    try {
      const workerA = workerOf(await kernelPid(a), daemon!.pid)
      const workerB = workerOf(await kernelPid(b), daemon!.pid)
      expect(workerA).not.toBe(workerB)

      // A long answer is streaming in alpha while beta's process dies.
      const firstDelta = a.waitForEvent(e => e.type === "llm.text_delta", 20_000)
      const alphaDone = a.waitForEvent(e => e.type === "llm.text_done", 30_000)
      a.submitPrompt("SLOW")
      await firstDelta
      const notice = b.waitForEvent(e => e.type === "system.notice" && String(e.payload.text).includes("Reopening the session"), 20_000)
      const reattached = b.waitForEvent(e => e.type === "session.attached" && e.session_id === "sv-beta", 30_000)
      process.kill(workerB, "SIGKILL")
      expect(String((await notice).payload.text)).toContain("signal")
      await reattached
      expect(String((await alphaDone).payload.text)).toContain("slow answer")
      expect(aEvents.some(e => e.type === "system.notice" && String(e.payload.text).includes("Reopening"))).toBe(false)

      // Beta continues from its saved history in a new worker.
      const restarted = workerOf(await kernelPid(b), daemon!.pid)
      expect(restarted).not.toBe(workerB)
      expect(alive(workerA)).toBe(true)
      expect(workerOf(await kernelPid(a), daemon!.pid)).toBe(workerA)
    } finally {
      a.close()
      b.close()
    }
  }, T)

  test("a client that opens another root moves to that root's worker", async () => {
    const owner = await session("sv-owner")
    const visitor = await session("sv-visitor")
    try {
      const ownerWorker = workerOf(await kernelPid(owner), daemon!.pid)
      const attached = visitor.waitForEvent(e => e.type === "session.attached" && e.session_id === "sv-owner")
      visitor.attachSession("sv-owner")
      await attached
      const echo = visitor.waitForEvent(e => e.type === "llm.text_done" && e.session_id === "sv-owner", 20_000)
      const idle = visitor.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
      visitor.submitPrompt("hello from visitor")
      expect(String((await echo).payload.text)).toContain("echo: hello from visitor")
      await idle
      expect(workerOf(await kernelPid(visitor), daemon!.pid)).toBe(ownerWorker)
    } finally {
      owner.close()
      visitor.close()
    }
  }, T)

  test("an idle worker exits and its root reopens in a new worker", async () => {
    const first = await session("sv-idle")
    const done = first.waitForEvent(e => e.type === "llm.text_done", 20_000)
    const idle = first.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
    first.submitPrompt("remember idle")
    await done
    await idle
    // Without a kernel, clients or work the worker leaves; its history stays.
    const workers = () => Bun.spawnSync(["pgrep", "-P", String(daemon!.pid)]).stdout.toString().trim().split(/\s+/).filter(Boolean).length
    const before = workers()
    first.close()
    let after = before
    for (let i = 0; i < 100 && after >= before; i++) {
      await Bun.sleep(100)
      after = workers()
    }
    expect(after).toBeLessThan(before)
    const again = client()
    await again.connect()
    try {
      const attached = again.waitForEvent(e => e.type === "session.attached" && e.session_id === "sv-idle")
      again.attachSession("sv-idle")
      await attached
      // The attach replay repeats the earlier answer first.
      const echo = again.waitForEvent(e => e.type === "llm.text_done" && String(e.payload.text).includes("after idle exit"), 20_000)
      again.submitPrompt("after idle exit")
      expect(String((await echo).payload.text)).toContain("echo: after idle exit")
    } finally {
      again.close()
    }
  }, T)

  const workerCount = () => Bun.spawnSync(["pgrep", "-P", String(daemon!.pid)]).stdout.toString().trim().split(/\s+/).filter(Boolean).length

  /** Waits until idle workers have exited; workers with live kernels stay. */
  async function settledWorkers(): Promise<number> {
    let count = workerCount()
    let stableSince = Date.now()
    while (Date.now() - stableSince < 3_000) {
      await Bun.sleep(100)
      const now = workerCount()
      if (now !== count) {
        count = now
        stableSince = Date.now()
      }
    }
    return count
  }

  test("clients that leave before their worker is ready do not stop the supervisor", async () => {
    // Without an idle lobby, each connection waits for a fresh worker.
    await settledWorkers()
    const select = JSON.stringify({ type: "workspace.select", payload: { path: workspace } }) + "\n"
    for (let i = 0; i < 5; i++) {
      const sock = await Bun.connect({ unix: sockPath, socket: { data() {} } })
      sock.write(select)
      sock.end()
    }
    await Bun.sleep(500)
    expect(alive(daemon!.pid)).toBe(true)
    const c = await session("sv-early-close")
    c.close()
  }, T)

  test.skipIf(!existsSync("/proc/self/fd"))("workers that exit leave no supervisor descriptors behind", async () => {
    const fds = () => readdirSync(`/proc/${daemon!.pid}/fd`).length
    const workers = await settledWorkers()
    const before = fds()
    for (const id of ["sv-fd-1", "sv-fd-2"]) (await session(id)).close()
    expect(await settledWorkers()).toBe(workers)
    expect(fds()).toBe(before)
  }, T)

  test("stopping the supervisor stops every worker and kernel", async () => {
    const c = await session("sv-stop")
    const kernel = await kernelPid(c)
    const worker = workerOf(kernel, daemon!.pid)
    c.close()
    daemon!.kill("SIGTERM")
    await daemon!.exited
    for (let i = 0; i < 100 && (alive(worker) || alive(kernel)); i++) await Bun.sleep(50)
    expect(alive(worker)).toBe(false)
    expect(alive(kernel)).toBe(false)
    daemon = null
  }, T)
})
