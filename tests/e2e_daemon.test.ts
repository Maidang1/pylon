import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { existsSync, mkdtempSync, mkdirSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { act, createElement } from "react"
import { testRender } from "@opentui/react/test-utils"
import { App } from "../src/index"
import { DaemonClient } from "../src/client/daemon-client"
import type { DaemonEnvelope } from "../src/client/protocol"

const REPO_ROOT = resolve(import.meta.dir, "..")
const PYLOND_BIN = resolve(REPO_ROOT, "zig/zig-out/bin/pylond")
const PYTHON_SCRIPT = resolve(REPO_ROOT, "python/ptc_worker/runtime.py")
const T = 30_000

// ---------------------------------------------------------------------------
// Scripted mock of the OpenAI Responses streaming API.
// ---------------------------------------------------------------------------

type Item = Record<string, any>
const requests: Array<{ instructions: string; input: Item[]; tools: boolean }> = []
let callSeq = 0

function sse(events: unknown[], delayMs = 0): Response {
  const enc = new TextEncoder()
  const stream = new ReadableStream({
    async start(ctrl) {
      try {
        for (const ev of events) {
          ctrl.enqueue(enc.encode(`data: ${JSON.stringify(ev)}\n\n`))
          if (delayMs) await Bun.sleep(delayMs)
        }
        ctrl.close()
      } catch {
        // Client went away (interrupt).
      }
    },
  })
  return new Response(stream, { headers: { "content-type": "text/event-stream" } })
}

const completed = { type: "response.completed", response: { usage: { input_tokens: 11, output_tokens: 7 } } }

function textEvents(text: string): unknown[] {
  const parts = text.match(/.{1,16}/gs) ?? [""]
  return [...parts.map((delta) => ({ type: "response.output_text.delta", delta })), completed]
}

function callEvents(codes: string[]): unknown[] {
  const events: unknown[] = []
  for (const code of codes) {
    const callId = `call_${++callSeq}`
    const item = { type: "function_call", id: `fc_${callSeq}`, call_id: callId, name: "python_repl", arguments: "" }
    const args = JSON.stringify({ code })
    events.push({ type: "response.output_item.added", item })
    events.push({ type: "response.function_call_arguments.delta", item_id: item.id, delta: args.slice(0, 5) })
    events.push({ type: "response.function_call_arguments.delta", item_id: item.id, delta: args.slice(5) })
    events.push({ type: "response.output_item.done", item: { ...item, arguments: args } })
  }
  events.push(completed)
  return events
}

function respond(body: any): Response {
  const input: Item[] = body.input ?? []
  requests.push({ instructions: String(body.instructions ?? ""), input, tools: Array.isArray(body.tools) })
  const last = input[input.length - 1] ?? {}
  if (!Array.isArray(body.tools)) {
    if (String(body.instructions).includes("safety reviewer")) {
      const prompt = String(input[0]?.content ?? "")
      const action = prompt.split("Action to review:")[1] ?? prompt
      if (action.includes("UNAVAILABLE")) return sse(textEvents("not json"))
      if (action.includes("SLOWREVIEW")) {
        return sse(textEvents(JSON.stringify({ decision: "allow", reason: "slow" })), 180)
      }
      const decision = action.includes("BLOCKME") ? { decision: "block", reason: "e2e says no" } : { decision: "allow", reason: "fine" }
      return sse(textEvents(JSON.stringify(decision)))
    }
    if (String(body.instructions).includes("compress")) return sse(textEvents(`SUMMARY of ${input.length - 1} items`))
    return sse(
      textEvents(
        JSON.stringify({
          proposals: [{ kind: "skill", name: "e2e-skill", reason: "seen in e2e", content: "# E2E Skill\nAlways run the tests.\n" }],
        }),
      ),
    )
  }
  if (last.type === "function_call_output") {
    const outputs = input.filter((i) => i.type === "function_call_output").slice(-2)
    return sse(textEvents(`DONE: ${outputs.map((o) => String(o.output).replace(/\n/g, " | ")).join(" || ")}`))
  }
  const content = String(last.content ?? "")
  if (content.startsWith("RUN:")) return sse(callEvents([content.slice(4).trim()]))
  if (content.startsWith("PAR:")) return sse(callEvents(["par_a = 1\nprint('A')", "par_b = 2\nprint('B')"]))
  if (content === "SLOW") return sse(Array.from({ length: 100 }, () => ({ type: "response.output_text.delta", delta: "." })), 100)
  if (content.startsWith("SUBTASK:")) return sse(textEvents(`child-result: ${content}`))
  return sse(textEvents(`echo: ${content} | history=${input.length}`))
}

/** The auto-mode reviewer's request (the main model's instructions mention the reviewer too). */
function isReview(r: (typeof requests)[number]): boolean {
  return !r.tools && r.instructions.includes("safety reviewer")
}

// ---------------------------------------------------------------------------

describe("pylond agent daemon E2E", () => {
  let tmpRoot = ""
  let homeDir = ""
  let workspaceDir = ""
  let sockPath = ""
  let daemonProc: ReturnType<typeof Bun.spawn> | null = null
  let mock: ReturnType<typeof Bun.serve> | null = null

  function newClient(onEvent?: (ev: DaemonEnvelope) => void): DaemonClient {
    return new DaemonClient({ socketPath: sockPath, homeDir, workspace: workspaceDir, autoSpawn: false, onEvent })
  }

  async function freshSession(id: string, onEvent?: (ev: DaemonEnvelope) => void): Promise<DaemonClient> {
    const c = newClient(onEvent)
    await c.connect()
    const snap = c.waitForEvent((e) => e.type === "session.snapshot" && e.session_id === id)
    c.createSession(`E2E ${id}`, id)
    await snap
    return c
  }

  async function execOnce(c: DaemonClient, code: string): Promise<DaemonEnvelope> {
    const idle = waitIdle(c)
    const done = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!${code}`)
    const ev = await done
    await idle
    return ev
  }

  async function waitIdle(c: DaemonClient): Promise<void> {
    await c.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
  }

  beforeAll(async () => {
    mock = Bun.serve({ port: 0, fetch: async (req) => respond(await req.json()) })
    tmpRoot = mkdtempSync(join(tmpdir(), "pylon-e2e-"))
    homeDir = join(tmpRoot, "home")
    workspaceDir = join(tmpRoot, "workspace")
    sockPath = join(tmpRoot, "pylond.sock")
    mkdirSync(homeDir, { recursive: true })
    mkdirSync(workspaceDir, { recursive: true })
    writeFileSync(join(workspaceDir, "sample.txt"), "l1\nl2\nl3\nhello world\nl5\n", "utf8")
    writeFileSync(join(workspaceDir, "AGENTS.md"), "Use tabs. E2E-AGENTS-MARKER\n", "utf8")

    daemonProc = Bun.spawn(
      [PYLOND_BIN, "--socket", sockPath, "--home", homeDir, "--workspace", workspaceDir, "--python-script", PYTHON_SCRIPT],
      { cwd: REPO_ROOT, stdin: "ignore", stdout: "ignore", stderr: "inherit" },
    )
    const probe = newClient()
    await probe.connect()
    const cfg = probe.waitForEvent((e) => e.type === "config.snapshot")
    probe.setConfig({ base_url: `http://127.0.0.1:${mock.port}/v1`, api_key: "sk-test-1234567890abcd", model: "mock-model" })
    await cfg
    probe.close()
  })

  afterAll(async () => {
    daemonProc?.kill()
    await daemonProc?.exited
    mock?.stop(true)
    if (tmpRoot) rmSync(tmpRoot, { recursive: true, force: true })
  })

  test("persistent Python variables, REPL echo and /vars", async () => {
    const c = await freshSession("sess-vars")
    expect((await execOnce(c, "counter = 41\ndata = [1, 2, 3]")).payload.ok).toBe(true)
    const r = await execOnce(c, "counter += 1\ncounter + sum(data)")
    expect(r.payload.ok).toBe(true)
    expect(r.payload.stdout).toBe("48\n")

    const varsP = c.waitForEvent((e) => e.type === "vars.snapshot")
    c.requestVars()
    const names = ((await varsP).payload.vars as Array<{ name: string }>).map((v) => v.name)
    expect(names).toEqual(expect.arrayContaining(["counter", "data"]))
    c.close()
  }, T)

  test("agent loop feeds tool output back to the model and keeps multi-turn history", async () => {
    const c = await freshSession("sess-loop")
    const before = requests.length
    const answer = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("RUN: x = 6 * 7\nprint('x is', x)")
    expect(String((await answer).payload.text)).toContain("x is 42")
    await waitIdle(c)

    // Second request carried the call and its output, paired by call_id.
    const second = requests[before + 1]!
    const call = second.input.find((i) => i.type === "function_call")!
    const output = second.input.find((i) => i.type === "function_call_output")!
    expect(output.call_id).toBe(call.call_id)
    expect(second.instructions).toContain("E2E-AGENTS-MARKER")

    const echo = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("remember?")
    // user, call, output, assistant, user → the model sees the whole conversation.
    expect(String((await echo).payload.text)).toContain("history=5")
    await waitIdle(c)
    c.close()
  }, T)

  test("parallel function calls are executed separately", async () => {
    const c = await freshSession("sess-par")
    const answer = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("PAR:")
    const text = String((await answer).payload.text)
    expect(text).toContain("A")
    expect(text).toContain("B")
    await waitIdle(c)
    const r = await execOnce(c, "par_a + par_b")
    expect(r.payload.stdout).toBe("3\n")
    c.close()
  }, T)

  test("interrupt aborts a streaming model response", async () => {
    const c = await freshSession("sess-int")
    const firstDelta = c.waitForEvent((e) => e.type === "llm.text_delta", 10_000)
    const notice = c.waitForEvent((e) => e.type === "system.notice" && String(e.payload.text).includes("Interrupted"), 5_000)
    const started = Date.now()
    c.submitPrompt("SLOW")
    await firstDelta
    c.interruptStream()
    await notice
    await waitIdle(c)
    expect(Date.now() - started).toBeLessThan(5_000)
    c.close()
  }, T)

  test("edit approval shows a real diff, rejection feedback reaches Python", async () => {
    const c = await freshSession("sess-edit")
    const approvalP = c.waitForEvent((e) => e.type === "approval.request")
    const doneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!edit.replace("sample.txt", "hello world", "hello pylon")`)
    const req = await approvalP
    expect(req.payload.kind).toBe("edit.replace")
    expect(String(req.payload.diff)).toContain("@@ -1,5 +1,5 @@\n l1\n l2\n l3\n-hello world\n+hello pylon\n l5")
    c.resolveApproval(String(req.payload.call_id), "allow")
    expect((await doneP).payload.ok).toBe(true)
    expect(readFileSync(join(workspaceDir, "sample.txt"), "utf8")).toContain("hello pylon")

    await waitIdle(c)
    const ambiguous = await execOnce(c, `edit.replace("sample.txt", "l", "L")`)
    expect(String(ambiguous.payload.error)).toContain("matches")

    const shReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "sh.run")
    const shDoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!sh.run("echo should_not_run", escalate=True, justification="needs the network")`)
    const shReq = await shReqP
    expect(shReq.payload.escalate).toBe(true)
    expect(shReq.payload.justification).toBe("needs the network")
    c.resolveApproval(String(shReq.payload.call_id), "reject", "Denied by E2E policy")
    const shDone = await shDoneP
    expect(shDone.payload.ok).toBe(false)
    expect(String(shDone.payload.error)).toContain("Rejected by user: Denied by E2E policy")
    c.close()
  }, T)

  test("policy: plan mode blocks writes, escalated sh.bg needs approval, paths outside workspace always ask", async () => {
    const c = await freshSession("sess-policy")
    c.setMode("plan")
    await c.waitForEvent((e) => e.type === "mode.changed")
    const blocked = await execOnce(c, `edit.create("plan.txt", "x")`)
    expect(String(blocked.payload.error)).toContain("Blocked by permission mode 'plan'")
    expect(existsSync(join(workspaceDir, "plan.txt"))).toBe(false)

    c.setMode("auto_edit")
    await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "auto_edit")
    expect((await execOnce(c, `edit.create("auto.txt", "ok")`)).payload.ok).toBe(true)

    const outsideP = c.waitForEvent((e) => e.type === "approval.request")
    const outsideDone = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!fs.write("../escape.txt", "x")`)
    const outside = await outsideP
    expect(outside.payload.outside_workspace).toBe(true)
    c.resolveApproval(String(outside.payload.call_id), "reject", "no")
    await outsideDone
    await waitIdle(c)
    expect(existsSync(join(tmpRoot, "escape.txt"))).toBe(false)

    const bgP = c.waitForEvent((e) => e.type === "approval.request")
    const bgDone = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!sh.bg("echo bg-out", name="bg-echo", escalate=True)`)
    const bg = await bgP
    expect(bg.payload.kind).toBe("sh.bg")
    const finished = c.waitForEvent((e) => e.type === "bg.task_done", 10_000)
    c.resolveApproval(String(bg.payload.call_id), "always")
    await bgDone
    await waitIdle(c)
    const done = await finished
    expect(done.payload.name).toBe("bg-echo")
    expect(String(done.payload.output)).toContain("bg-out")
    // "always" covered exactly this command.
    expect((await execOnce(c, `sh.bg("echo bg-out", name="again", escalate=True)`)).payload.ok).toBe(true)
    c.close()
  }, T)

  test("Plan withdraws a pending write and a late approval cannot publish it", async () => {
    const c = await freshSession("sess-mode-change")
    try {
      const req = c.waitForEvent((e) => e.type === "approval.request")
      const end = c.waitForEvent((e) => e.type === "ptc.exec_end")
      c.submitPrompt('RUN: edit.create("stale-approval.txt", "contents")')
      const id = String((await req).payload.call_id)
      c.setMode("plan")
      c.resolveApproval(id, "allow")
      expect((await end).payload.ok).toBe(false)
      expect(existsSync(join(workspaceDir, "stale-approval.txt"))).toBe(false)
    } finally {
      c.close()
    }
  }, T)

  test("creating an existing file preserves it and large files support ranged reads", async () => {
    const c = await freshSession("sess-file-tools")
    try {
      c.setMode("auto_edit")
      const path = join(workspaceDir, "large-build.log")
      writeFileSync(path, "x".repeat(5 * 1024 * 1024) + "\nlast line")
      expect((await execOnce(c, 'fs.read("large-build.log", 2, 2)')).payload.stdout).toContain("last line")
      expect((await execOnce(c, 'fs.read("large-build.log", 1, 1)')).payload.ok).toBe(false)
      const existing = join(workspaceDir, "handwritten.ts")
      writeFileSync(existing, "// handwritten")
      const r = await execOnce(c, 'edit.create("handwritten.ts", "// generated")')
      expect(r.payload.ok).toBe(false)
      expect(String(r.payload.error)).toContain("already exists")
      expect(readFileSync(existing, "utf8")).toBe("// handwritten")
    } finally {
      c.close()
    }
  }, T)

  test("two workspaces share a daemon and config but keep their tools and sessions local", async () => {
    const a = await freshSession("sess-project-a")
    const bDir = join(tmpRoot, "second-project")
    mkdirSync(bDir)
    writeFileSync(join(bDir, "sample.txt"), "only in the second project")
    const b = new DaemonClient({ workspace: bDir, socketPath: sockPath })
    try {
      await b.connect()
      const snapshot = b.waitForEvent((e) => e.type === "session.snapshot")
      b.attachSession()
      const ev = await snapshot
      expect(ev.payload.workspace).toBe(bDir)
      expect(ev.session_id).not.toBe("sess-project-a")
      expect((await execOnce(b, 'fs.read("sample.txt")')).payload.stdout).toContain("only in the second project")
      expect((await execOnce(a, 'fs.read("sample.txt")')).payload.stdout).not.toContain("only in the second project")
      const list = b.waitForEvent((e) => e.type === "session.list_result")
      b.listSessions()
      expect((await list).payload.sessions.every((s: { workspace: string }) => s.workspace === bDir)).toBe(true)
    } finally {
      a.close()
      b.close()
    }
  }, T)

  test("shell commands are killed on interrupt", async () => {
    const c = await freshSession("sess-shkill")
    const doneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!sh.run("sleep 30")`)
    await Bun.sleep(1000)
    const started = Date.now()
    c.interruptStream()
    const done = await doneP
    expect(done.payload.ok).toBe(false)
    expect(Date.now() - started).toBeLessThan(3_000)
    c.close()
  }, T)

  test("interrupt stops a running Python cell (inside the sandbox) and keeps the kernel", async () => {
    const c = await freshSession("sess-cellkill")
    await execOnce(c, "kept = 7")
    const doneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!import time\nwhile True: time.sleep(0.05)`)
    await Bun.sleep(1000)
    c.interruptStream()
    const done = await doneP
    expect(done.payload.ok).toBe(false)
    expect(String(done.payload.error)).toContain("KeyboardInterrupt")
    await waitIdle(c)
    expect((await execOnce(c, "kept")).payload.stdout).toBe("7\n")
    c.close()
  }, T)

  test("RLM subagents run real agent loops in child sessions", async () => {
    const c = await freshSession("sess-rlm")
    const tree = c.waitForEvent(
      (e) => e.type === "rlm.tree_update" && (e.payload.nodes as any[]).length === 2 && (e.payload.nodes as any[]).every((n) => n.status === "done"),
      20_000,
    )
    const r = await execOnce(c, `res = await rlm.gather(["SUBTASK: alpha", {"task": "SUBTASK: beta", "name": "beta"}])\n[x["result"] for x in res]`)
    expect(r.payload.ok).toBe(true)
    expect(String(r.payload.stdout)).toContain("child-result: SUBTASK: alpha")
    expect(String(r.payload.stdout)).toContain("child-result: SUBTASK: beta")
    const nodes = (await tree).payload.nodes as any[]
    expect(nodes.map((n) => n.name)).toContain("beta")
    expect(nodes[0].session_id).toMatch(/^sess-rlm-sub/)

    const bgDone = c.waitForEvent((e) => e.type === "bg.task_done", 20_000)
    const spawn = await execOnce(c, `h = await rlm.spawn("SUBTASK: audit", name="bg-audit")\nh["status"]`)
    expect(spawn.payload.ok).toBe(true)
    const done = await bgDone
    expect(done.payload.name).toBe("bg-audit")
    expect(done.payload.status).toBe("done")
    expect(String(done.payload.result)).toContain("child-result")
    c.close()
  }, T)

  test("sessions are isolated: separate kernels and event streams", async () => {
    const seenByB: string[] = []
    const a = await freshSession("sess-iso-a")
    const b = await freshSession("sess-iso-b", (ev) => {
      if (ev.session_id) seenByB.push(ev.session_id)
    })
    await execOnce(a, "only_in_a = 1")
    const r = await execOnce(b, "'only_in_a' in globals()")
    expect(r.payload.stdout).toBe("False\n")
    expect(seenByB.every((sid) => sid === "sess-iso-b")).toBe(true)

    const errP = a.waitForEvent((e) => e.type === "error")
    a.createSession("bad", "../escape")
    expect(String((await errP).payload.message)).toContain("Invalid session id")
    a.close()
    b.close()
  }, T)

  test("kernel crash is reported and the kernel restarts and revives the last completed turn; stray fd writes don't break the protocol", async () => {
    const c = await freshSession("sess-crash")
    await execOnce(c, "before = 1")
    // Wait briefly so the turn-end async snapshot_state finishes writing kernel-state.dill.
    await Bun.sleep(200)

    const crash = await execOnce(c, "unsaved = 99\nimport os\nos._exit(3)")
    expect(crash.payload.ok).toBe(false)
    expect(String(crash.payload.error)).toContain("kernel")

    const restarted = c.waitForEvent((e) => e.type === "ptc.kernel_started" && e.payload.restarted === true, 20_000)
    const after = await execOnce(c, "import os, subprocess\nos.write(1, b'garbage-not-json\\n')\nsubprocess.run(['echo', 'child-out'])\n(before if 'before' in globals() else None, 'unsaved' in globals())")
    const startedEv = await restarted
    expect(after.payload.ok).toBe(true)
    if (startedEv.payload.revived) {
      expect(String(after.payload.stdout)).toContain("(1, False)")
    } else {
      expect(String(after.payload.stdout)).toContain("(None, False)")
    }
    c.close()
  }, T)

  test("pending approvals are re-sent on attach and never replayed from the log", async () => {
    const c = await freshSession("sess-pending")
    const reqP = c.waitForEvent((e) => e.type === "approval.request")
    const doneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!edit.create("pending.txt", "p")`)
    const req = await reqP

    const types: string[] = []
    const late = newClient((ev) => types.push(ev.type))
    await late.connect()
    const resent = late.waitForEvent((e) => e.type === "approval.request")
    late.attachSession("sess-pending")
    expect((await resent).payload.call_id).toBe(req.payload.call_id)
    late.resolveApproval(String(req.payload.call_id), "allow")
    expect((await doneP).payload.ok).toBe(true)
    late.close()

    const replayed: string[] = []
    const r = newClient((ev) => replayed.push(ev.type))
    await r.connect()
    const snap = r.waitForEvent((e) => e.type === "session.snapshot")
    r.attachSession("sess-pending")
    await snap
    expect(replayed[0]).toBe("session.attached")
    expect(replayed).toContain("ptc.exec_end")
    expect(replayed).not.toContain("approval.request")
    r.close()
    c.close()
  }, T)

  test("/compact restarts history from a model summary", async () => {
    const c = await freshSession("sess-compact")
    const first = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("hello")
    await first
    await waitIdle(c)
    const summary = c.waitForEvent((e) => e.type === "compact.summary", 20_000)
    c.runCompact()
    expect(String((await summary).payload.summary)).toContain("SUMMARY of 2 items")
    await waitIdle(c)
    const next = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("after")
    expect(String((await next).payload.text)).toContain("history=2")
    const file = readFileSync(join(homeDir, "sessions", "sess-compact.jsonl"), "utf8")
    expect(file).toContain('"type":"compaction"')
    c.close()
  }, T)

  test("/refine proposals come from the model and are applied by id only", async () => {
    const c = await freshSession("sess-refine")
    const first = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("learn from me")
    await first
    await waitIdle(c)

    const propP = c.waitForEvent((e) => e.type === "harness.refine_proposal", 20_000)
    c.runRefine()
    const proposals = (await propP).payload.proposals as Array<{ id: string; target: string; diff: string }>
    expect(proposals[0]!.target).toBe(join(workspaceDir, ".pylon/skills/e2e-skill/SKILL.md"))
    expect(proposals[0]!.diff).toContain("+# E2E Skill")

    const errP = c.waitForEvent((e) => e.type === "error")
    c.send("refine.apply", { id: "ref-999", target: "/tmp/evil", content: "x" })
    expect(String((await errP).payload.message)).toContain("Unknown")

    const upd = c.waitForEvent((e) => e.type === "harness.skills_update")
    c.applyRefine(proposals[0]!.id)
    expect((await upd).payload.skills_count).toBe(1)
    expect(readFileSync(proposals[0]!.target, "utf8")).toContain("Always run the tests")
    c.close()
  }, T)

  test("/clear starts a new session and keeps the old one on disk", async () => {
    const c = await freshSession("sess-clear")
    const first = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("one")
    await first
    await waitIdle(c)

    const attached = c.waitForEvent((e) => e.type === "session.attached" && e.payload.session_id !== "sess-clear")
    c.createSession("New PTC Session")
    await attached
    expect(readFileSync(join(homeDir, "sessions", "sess-clear.jsonl"), "utf8")).toContain('"type":"turn"')
    c.close()
  }, T)

  test("/config persists with owner-only permissions", async () => {
    const c = newClient()
    await c.connect()
    const cfgP = c.waitForEvent((e) => e.type === "config.snapshot")
    c.getConfig()
    const cfg = await cfgP
    expect(cfg.payload.api_key_masked).toBe("sk-...abcd")
    expect(cfg.payload.model).toBe("mock-model")
    const path = join(homeDir, "config.json")
    expect(JSON.parse(readFileSync(path, "utf8")).api_key).toBe("sk-test-1234567890abcd")
    expect(statSync(path).mode & 0o777).toBe(0o600)
    expect(statSync(sockPath).mode & 0o777).toBe(0o600)
    c.close()
  }, T)

  test("a second daemon refuses to take over a live socket", async () => {
    const second = Bun.spawn([PYLOND_BIN, "--socket", sockPath, "--home", homeDir, "--workspace", workspaceDir], {
      stdin: "ignore",
      stdout: "ignore",
      stderr: "ignore",
    })
    expect(await second.exited).not.toBe(0)
    const c = newClient()
    await c.connect()
    const list = c.waitForEvent((e) => e.type === "session.list_result")
    c.listSessions()
    expect(((await list).payload.sessions as unknown[]).length).toBeGreaterThan(0)
    c.close()
  }, T)

  test("SIGTERM shuts down cleanly while a kernel and a pending approval are live", async () => {
    const root = mkdtempSync(join(tmpdir(), "pylon-term-"))
    const sock = join(root, "pylond.sock")
    const proc = Bun.spawn(
      [PYLOND_BIN, "--socket", sock, "--home", join(root, "home"), "--workspace", workspaceDir, "--python-script", PYTHON_SCRIPT],
      { stdin: "ignore", stdout: "ignore", stderr: "inherit" },
    )
    try {
      const c = new DaemonClient({ socketPath: sock, autoSpawn: false })
      await c.connect()
      const snap = c.waitForEvent((e) => e.type === "session.snapshot")
      c.createSession("term", "sess-term")
      await snap
      await execOnce(c, "alive = True")
      const reqP = c.waitForEvent((e) => e.type === "approval.request")
      c.submitPrompt(`!edit.create("never.txt", "x")`)
      await reqP
      const started = Date.now()
      proc.kill("SIGTERM")
      expect(await proc.exited).toBe(0)
      expect(Date.now() - started).toBeLessThan(5_000)
      expect(existsSync(sock)).toBe(false)
      expect(existsSync(join(workspaceDir, "never.txt"))).toBe(false)
      c.close()
    } finally {
      proc.kill("SIGKILL")
      rmSync(root, { recursive: true, force: true })
    }
  }, T)

  test("DaemonClient auto-restarts a stale pylond and reopens the workspace with redo available", async () => {
    const staleRoot = mkdtempSync(join(tmpdir(), "pylon-stale-"))
    const staleHome = join(staleRoot, "home")
    const staleSock = join(staleRoot, "pylond.sock")
    const project = join(staleRoot, "project")
    mkdirSync(project)
    const pidPath = `${staleSock}.pid`
    mkdirSync(staleHome, { recursive: true })

    let oldPid: number | null = null
    let newPid: number | null = null
    let c1: DaemonClient | null = null
    let c2: DaemonClient | null = null
    const opts = { socketPath: staleSock, homeDir: staleHome, workspace: project, daemonBin: PYLOND_BIN, autoSpawn: true }
    try {
      c1 = new DaemonClient(opts)
      await c1.connect()
      oldPid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10)
      expect(Number.isInteger(oldPid) && oldPid > 1).toBe(true)
      expect((await execOnce(c1, 'open("generated.txt", "w").write("agent")')).payload.ok).toBe(true)
      const notes = join(project, "notes.md")
      writeFileSync(notes, "manual notes")
      const undo = c1.waitForEvent((e) => e.type === "session.restore_result")
      const idle = waitIdle(c1)
      c1.undo()
      await undo
      await idle
      expect(existsSync(join(project, "generated.txt"))).toBe(false)
      expect(readFileSync(notes, "utf8")).toBe("manual notes")
      const modeChanged = c1.waitForEvent((e) => e.type === "mode.changed")
      c1.setMode("plan")
      await modeChanged
      c1.close()
      c1 = null

      const past = new Date(statSync(PYLOND_BIN).mtimeMs - 3600_000)
      utimesSync(pidPath, past, past)

      c2 = new DaemonClient(opts)
      await c2.connect()
      newPid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10)
      expect(newPid).not.toBe(oldPid)
      writeFileSync(notes, "updated while disconnected")
      const redo = c2.waitForEvent((e) => e.type === "session.restore_result")
      const redoIdle = waitIdle(c2)
      c2.redo()
      expect((await redo).payload.op).toBe("redo")
      await redoIdle
      expect(readFileSync(join(project, "generated.txt"), "utf8")).toBe("agent")
      expect(readFileSync(notes, "utf8")).toBe("updated while disconnected")
      expect((await execOnce(c2, "2 + 2")).payload.stdout).toBe("4\n")
    } finally {
      c1?.close()
      c2?.close()
      for (const pid of [newPid, oldPid]) {
        if (pid && Number.isInteger(pid) && pid > 1) {
          try {
            process.kill(pid, "SIGTERM")
          } catch {}
        }
      }
      rmSync(staleRoot, { recursive: true, force: true })
    }
  }, T)

  test("shell.exec runs without approval even in plan mode, streams output, triggers LLM response, and replays", async () => {
    const c = await freshSession("sess-shell-mode")
    c.setMode("plan")
    await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "plan")

    const deltas: Array<{ stream: string; chunk: string }> = []
    const cEvents = newClient((ev) => {
      if (ev.type === "shell.output_delta") {
        deltas.push({ stream: String(ev.payload.stream), chunk: String(ev.payload.chunk) })
      }
    })
    await cEvents.connect()
    const attached = cEvents.waitForEvent((e) => e.type === "session.snapshot" && e.session_id === "sess-shell-mode")
    cEvents.attachSession("sess-shell-mode")
    await attached

    const before = requests.length
    const startP = cEvents.waitForEvent((e) => e.type === "shell.exec_start", 10_000)
    const endP = cEvents.waitForEvent((e) => e.type === "shell.exec_end", 10_000)
    const answerP = cEvents.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    cEvents.execShell("echo hello-shell; echo err-shell >&2; exit 2")

    const startEv = await startP
    const endEv = await endP
    const answerEv = await answerP
    await waitIdle(cEvents)

    expect(startEv.payload.command).toBe("echo hello-shell; echo err-shell >&2; exit 2")
    expect(endEv.payload.exit_code).toBe(2)
    expect(String(endEv.payload.stdout)).toContain("hello-shell")
    expect(String(endEv.payload.stderr)).toContain("err-shell")
    expect(deltas.some((d) => d.stream === "stdout" && d.chunk.includes("hello-shell"))).toBe(true)
    expect(deltas.some((d) => d.stream === "stderr" && d.chunk.includes("err-shell"))).toBe(true)

    // Shell output automatically triggers an LLM call with the command & output in history
    const req = requests[before]!
    expect(req).toBeDefined()
    const shellHist = req.input.find((i) => String(i.content ?? "").includes("[User ran shell command]"))
    expect(shellHist).toBeDefined()
    expect(String(shellHist?.content ?? "")).toContain("hello-shell")
    expect(String(shellHist?.content ?? "")).toContain("err-shell")
    expect(String(shellHist?.content ?? "")).toContain("exit_code: 2")
    expect(String(answerEv.payload.text)).toContain("[User ran shell command]")
    expect(String(answerEv.payload.text)).toContain("hello-shell")

    // Replaying session restores shell.exec_start, shell.exec_end, and llm.text_done
    const replayed: string[] = []
    const r = newClient((ev) => replayed.push(ev.type))
    await r.connect()
    const snap = r.waitForEvent((e) => e.type === "session.snapshot")
    r.attachSession("sess-shell-mode")
    await snap
    expect(replayed).toContain("shell.exec_start")
    expect(replayed).toContain("shell.exec_end")
    expect(replayed).toContain("llm.text_done")
    expect(replayed).not.toContain("shell.output_delta")

    r.close()
    cEvents.close()
    c.close()
  }, T)

  test("shell.exec cancels cleanly on interruptStream() without calling LLM", async () => {
    const c = await freshSession("sess-shell-cancel")
    const before = requests.length
    const startP = c.waitForEvent((e) => e.type === "shell.exec_start", 10_000)
    const endP = c.waitForEvent((e) => e.type === "shell.exec_end", 10_000)
    const started = Date.now()
    c.execShell("sleep 30")
    await startP
    await Bun.sleep(250)
    c.interruptStream()
    const endEv = await endP
    await waitIdle(c)
    expect(endEv.payload.cancelled).toBe(true)
    expect(Date.now() - started).toBeLessThan(3_000)
    expect(requests.length).toBe(before)
    c.close()
  }, T)

  test("/undo and /redo restore workspace files, model history, and emit session.snapshot", async () => {
    const c = await freshSession("sess-undo-redo")
    const target = join(workspaceDir, "undo_target.txt")
    const created = join(workspaceDir, "undo_created.txt")
    writeFileSync(target, "original\n", "utf8")

    const first = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("turn one")
    await first
    await waitIdle(c)

    // Turn 2: modify existing file and create a new file via Python.
    await execOnce(c, `open(${JSON.stringify(target)}, "w").write("modified\\n")\nopen(${JSON.stringify(created)}, "w").write("new\\n")`)
    expect(readFileSync(target, "utf8")).toBe("modified\n")
    expect(existsSync(created)).toBe(true)

    const notes = join(workspaceDir, "editor-notes.md")
    writeFileSync(notes, "written after the agent finished")
    const order: string[] = []
    const cWatch = newClient((ev) => {
      if (ev.session_id === "sess-undo-redo" && ["session.attached", "session.snapshot", "session.restore_result"].includes(ev.type)) {
        order.push(ev.type)
      }
    })
    await cWatch.connect()
    const watchAttach = cWatch.waitForEvent((e) => e.type === "session.snapshot")
    cWatch.attachSession("sess-undo-redo")
    await watchAttach
    order.length = 0

    const undoDone = cWatch.waitForEvent((e) => e.type === "session.restore_result" && e.payload.op === "undo", 20_000)
    c.undo()
    const undoRes = await undoDone
    await waitIdle(c)
    expect(undoRes.payload.redo_available).toBe(true)
    expect(order).toEqual(["session.attached", "session.snapshot", "session.restore_result"])
    expect(readFileSync(target, "utf8")).toBe("original\n")
    expect(existsSync(created)).toBe(false)

    expect(readFileSync(notes, "utf8")).toBe("written after the agent finished")
    const changed = c.waitForEvent((e) => e.type === "mode.changed")
    c.setMode("plan")
    await changed
    writeFileSync(notes, "updated after undo")
    // Redo brings only the agent changes back.
    order.length = 0
    const redoDone = cWatch.waitForEvent((e) => e.type === "session.restore_result" && e.payload.op === "redo", 20_000)
    c.redo()
    const redoRes = await redoDone
    await waitIdle(c)
    expect(redoRes.payload.redo_available).toBe(false)
    expect(order).toEqual(["session.attached", "session.snapshot", "session.restore_result"])
    expect(readFileSync(target, "utf8")).toBe("modified\n")
    expect(existsSync(created)).toBe(true)

    expect(readFileSync(notes, "utf8")).toBe("updated after undo")
    cWatch.close()
    c.close()
  }, T)

  test("rewind preserves edits between turns and refuses conflicting edits before changing files", async () => {
    const c = await freshSession("sess-rewind-edits")
    const first = join(workspaceDir, "first.txt")
    const second = join(workspaceDir, "second.txt")
    const manual = join(workspaceDir, "between-turns.txt")
    try {
      await execOnce(c, 'open("first.txt", "w").write("one")')
      writeFileSync(manual, "user draft")
      await execOnce(c, 'open("second.txt", "w").write("two")')
      writeFileSync(first, "hand edited")
      const listing = c.waitForEvent((e) => e.type === "turn.list_result")
      c.listTurns()
      const oldest = Number((await listing).payload.items.at(-1).id)
      const conflict = c.waitForEvent((e) => e.type === "error")
      const idle = waitIdle(c)
      c.undo(oldest)
      expect(String((await conflict).payload.message)).toContain("changed after")
      await idle
      expect(readFileSync(first, "utf8")).toBe("hand edited")
      expect(readFileSync(second, "utf8")).toBe("two")

      writeFileSync(first, "one")
      const restored = c.waitForEvent((e) => e.type === "session.restore_result")
      c.undo(oldest)
      await restored
      expect(readFileSync(manual, "utf8")).toBe("user draft")
      expect(existsSync(first)).toBe(false)
      expect(existsSync(second)).toBe(false)
    } finally {
      c.close()
    }
  }, T)

  test("/undo across /compact restores pre-compaction history", async () => {
    const c = await freshSession("sess-undo-compact")
    const t1 = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("alpha")
    await t1
    await waitIdle(c)

    const t2 = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("beta")
    await t2
    await waitIdle(c)

    const cmp = c.waitForEvent((e) => e.type === "compact.summary", 20_000)
    c.runCompact()
    await cmp
    await waitIdle(c)

    const t3 = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("gamma")
    expect(String((await t3).payload.text)).toContain("history=2")
    await waitIdle(c)

    // Rewind to before turn 2 (the "beta" turn), which crosses the compaction entry.
    const turnsP = c.waitForEvent((e) => e.type === "turn.list_result")
    c.listTurns()
    const turns = (await turnsP).payload.items as Array<{ id: number; label: string }>
    const betaTurn = turns.find((t) => t.label === "beta")!
    expect(betaTurn).toBeDefined()

    const undoDone = c.waitForEvent((e) => e.type === "session.restore_result", 20_000)
    c.undo(betaTurn.id, false)
    await undoDone
    await waitIdle(c)

    // Pre-compaction turn 1 (user + assistant = 2) + undo developer notice (1) + new user prompt (1) = 4.
    const t4 = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("delta")
    expect(String((await t4).payload.text)).toContain("history=4")
    await waitIdle(c)
    c.close()
  }, T)

  test("sandbox: ask mode confines Python and sh.run, plan is read-only, full_access restarts the kernel without it", async () => {
    const c = await freshSession("sess-sandbox")
    const snap = c.waitForEvent((e) => e.type === "session.snapshot")
    c.attachSession("sess-sandbox")
    if ((await snap).payload.sandbox === "unavailable") {
      console.warn("no OS sandbox on this machine; skipping sandbox E2E")
      c.close()
      return
    }
    // Outside both the workspace and /tmp (which stays writable in the sandbox).
    const outside = join(REPO_ROOT, "zig/zig-out/e2e-outside-sandbox.txt")
    rmSync(outside, { force: true })
    const started = c.waitForEvent((e) => e.type === "ptc.kernel_started")
    const ask = await execOnce(
      c,
      [
        "import urllib.request",
        "open('inside.txt', 'w').write('ok')",
        "res = []",
        `for p in [${JSON.stringify(outside)}]:`,
        "    try: open(p, 'w').write('x'); res.append('wrote')",
        "    except OSError as e: res.append(type(e).__name__)",
        "try: urllib.request.urlopen('http://1.1.1.1', timeout=3); res.append('net')",
        "except Exception: res.append('no-net')",
        "res.append(sh.run('touch sh-inside.txt && echo sh-ok')['stdout'].strip())",
        "res",
      ].join("\n"),
    )
    expect((await started).payload.sandbox).toBe("workspace_write")
    expect(ask.payload.ok).toBe(true)
    expect(String(ask.payload.stdout)).toContain("no-net")
    expect(String(ask.payload.stdout)).toContain("sh-ok")
    expect(String(ask.payload.stdout)).not.toContain("wrote")
    expect(existsSync(outside)).toBe(false)
    expect(readFileSync(join(workspaceDir, "inside.txt"), "utf8")).toBe("ok")

    const outCwdReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "sh.run")
    const outCwdDoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`!sh.run("echo out", cwd="/tmp")`)
    const outCwdReq = await outCwdReqP
    expect(outCwdReq.payload.outside_workspace).toBe(true)
    expect(outCwdReq.payload.escalate).toBe(true)
    c.resolveApproval(String(outCwdReq.payload.call_id), "reject", "no outside shell")
    await outCwdDoneP
    await waitIdle(c)

    c.setMode("plan")
    await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "plan")
    const ro = c.waitForEvent((e) => e.type === "ptc.kernel_started")
    const plan = await execOnce(
      c,
      "try: open('plan-native.txt', 'w'); r = 'wrote'\nexcept OSError: r = 'read-only'\n(r, sh.run('cat inside.txt')['stdout'], sh.run('touch plan-sh.txt')['exit_code'] != 0)",
    )
    expect((await ro).payload.sandbox).toBe("read_only")
    expect(String(plan.payload.stdout)).toContain("('read-only', 'ok', True)")
    expect(existsSync(join(workspaceDir, "plan-native.txt"))).toBe(false)
    const esc = await execOnce(c, `sh.run("touch plan-esc.txt", escalate=True, justification="x")`)
    expect(String(esc.payload.error)).toContain("Blocked by permission mode 'plan'")
    const planOutCwd = await execOnce(c, `sh.run("echo out", cwd="/tmp")`)
    expect(String(planOutCwd.payload.error)).toContain("Blocked by permission mode 'plan' (sh.run outside the sandbox is not allowed)")

    c.setMode("full_access")
    await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "full_access")
    const free = c.waitForEvent((e) => e.type === "ptc.kernel_started")
    const full = await execOnce(c, `open(${JSON.stringify(outside)}, 'w').write('x')`)
    expect((await free).payload.sandbox).toBe("none")
    expect(full.payload.ok).toBe(true)
    expect(existsSync(outside)).toBe(true)
    rmSync(outside, { force: true })
    c.close()
  }, T)

  test("auto mode: Python stays sandboxed and the reviewer approves or blocks only what leaves the sandbox", async () => {
    const c = await freshSession("sess-auto")
    const snap = c.waitForEvent((e) => e.type === "session.snapshot")
    c.attachSession("sess-auto")
    if ((await snap).payload.sandbox === "unavailable") {
      console.warn("no OS sandbox on this machine; skipping sandboxed auto E2E")
      c.close()
      return
    }
    c.setMode("auto")
    await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "auto")
    const outside = join(REPO_ROOT, "zig/zig-out/e2e-outside-auto.txt")
    rmSync(outside, { force: true })
    const nativeOutside = [
      `try: open(${JSON.stringify(outside)}, 'w').write('x'); r = 'wrote'`,
      "except OSError: r = 'denied'",
      "print('native', r)",
    ].join("\n")

    // Ordinary work runs in the sandbox without any review.
    const before = requests.length
    const started = c.waitForEvent((e) => e.type === "ptc.kernel_started")
    const local = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`RUN: ${nativeOutside}\nprint(sh.run('echo sandboxed-ok')['stdout'])`)
    expect((await started).payload.sandbox).toBe("workspace_write")
    const localOut = String((await local).payload.stdout)
    expect(localOut).toContain("native denied")
    expect(localOut).toContain("sandboxed-ok")
    await waitIdle(c)
    expect(requests.slice(before).some(isReview)).toBe(false)

    // An escalated command goes to the reviewer as a resolved command, and the agent's reason is labelled as such.
    const escBefore = requests.length
    const esc = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`RUN: print(sh.run('echo escalated-ok', escalate=True, justification='needs the network')['stdout'])`)
    expect(String((await esc).payload.stdout)).toContain("escalated-ok")
    await waitIdle(c)
    const escReview = requests.slice(escBefore).find(isReview)
    expect(escReview).toBeDefined()
    const escPrompt = String(escReview!.input[0]!.content)
    expect(escPrompt).toContain("Run a shell command outside the sandbox (sh.run)")
    expect(escPrompt).toContain("echo escalated-ok")
    expect(escPrompt).toContain(`Working directory: ${workspaceDir}`)
    expect(escPrompt).toContain("it grants nothing):\nneeds the network")
    // The reviewer judges the command itself, not the cell around it.
    expect(escPrompt.split("Action to review:")[1]).not.toContain("print(")

    // A blocked escalation tells the user and the model, and the model is told not to work around it.
    const notice = c.waitForEvent((e) => e.type === "system.notice" && String(e.payload.text).includes("Auto mode blocked"), 20_000)
    const answer = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt(`RUN: sh.run('echo BLOCKME', escalate=True, justification='x')`)
    expect(String((await notice).payload.text)).toBe("Auto mode blocked a command outside the sandbox: e2e says no")
    const blocked = String((await answer).payload.text)
    expect(blocked).toContain("Blocked by the auto-mode safety reviewer: e2e says no")
    expect(blocked).toContain("Do not try to reach the same outcome through a workaround or indirect execution")
    await waitIdle(c)

    // A host write outside the workspace is reviewed too; approving it does not lift the sandbox.
    const wrBefore = requests.length
    const wr = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
    c.submitPrompt(`RUN: fs.write(${JSON.stringify(outside)}, "host")\n${nativeOutside}`)
    expect(String((await wr).payload.stdout)).toContain("native denied")
    await waitIdle(c)
    expect(readFileSync(outside, "utf8")).toBe("host")
    const wrReview = requests.slice(wrBefore).find(isReview)
    expect(String(wrReview?.input[0]?.content)).toContain(`Write ${outside} outside the workspace (fs.write)`)
    rmSync(outside, { force: true })

    const instructions = requests.filter((r) => !isReview(r)).at(-1)!.instructions
    expect(instructions).toContain("escalate=True")
    expect(instructions).toContain("A safety reviewer approves or blocks it")
    c.close()
  }, T)

  test("permission fixes: .git protection, symlink real path, ask->auto_edit upgrade, cwd-scoped exec, rlm ! isolation", async () => {
    const c = await freshSession("sess-perm-fixes")
    const outsideDir = join(tmpRoot, "outside-target")
    mkdirSync(outsideDir, { recursive: true })
    mkdirSync(join(workspaceDir, ".git"), { recursive: true })
    const linkPath = join(workspaceDir, "escape-link")
    symlinkSync(outsideDir, linkPath)

    try {
      // 1. In ask mode, resolving a workspace edit with "always" transitions to auto_edit,
      // and switching back to ask restores edit approvals (no hidden always_edit).
      const req1P = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "edit.create")
      const modeP = c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "auto_edit")
      const done1P = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`!edit.create("ws-upgrade.txt", "one")`)
      const req1 = await req1P
      c.resolveApproval(String(req1.payload.call_id), "always")
      await modeP
      expect((await done1P).payload.ok).toBe(true)
      await waitIdle(c)
      expect((await execOnce(c, `edit.create("ws-upgrade-2.txt", "two")`)).payload.ok).toBe(true)

      c.setMode("ask")
      await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "ask")
      const req2P = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "edit.create")
      const done2P = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`!edit.create("ws-ask-again.txt", "three")`)
      const req2 = await req2P
      c.resolveApproval(String(req2.payload.call_id), "reject", "stop")
      await done2P
      await waitIdle(c)
      expect(existsSync(join(workspaceDir, "ws-ask-again.txt"))).toBe(false)

      // 2. Even in auto_edit, Host SDK writes to .git ask for approval and mark escalate=true.
      c.setMode("auto_edit")
      await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "auto_edit")
      const gitReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "fs.write")
      const gitDoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`!fs.write(".git/config", "[core]\\n")`)
      const gitReq = await gitReqP
      expect(gitReq.payload.outside_workspace).toBe(false)
      expect(gitReq.payload.escalate).toBe(true)
      expect(gitReq.payload.path).toBe(".git/config")
      c.resolveApproval(String(gitReq.payload.call_id), "reject", "no git edit")
      await gitDoneP
      await waitIdle(c)
      expect(existsSync(join(workspaceDir, ".git/config"))).toBe(false)

      // 3. Symlink escape reports the resolved real target path, not the workspace-relative symlink.
      const realSymTarget = join(realpathSync(outsideDir), "sym.txt")
      const symReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "fs.write")
      const symDoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`!fs.write("escape-link/sym.txt", "secret")`)
      const symReq = await symReqP
      expect(symReq.payload.outside_workspace).toBe(true)
      expect(symReq.payload.path).toBe(realSymTarget)
      c.resolveApproval(String(symReq.payload.call_id), "reject", "no symlink escape")
      await symDoneP
      await waitIdle(c)
      expect(existsSync(realSymTarget)).toBe(false)

      // 4. "always" on sh.run is scoped to (cwd, command): a different cwd still asks.
      const sh1ReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "sh.run")
      const sh1DoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`!sh.run("echo cwd-scoped", escalate=True)`)
      const sh1Req = await sh1ReqP
      c.resolveApproval(String(sh1Req.payload.call_id), "always")
      expect((await sh1DoneP).payload.ok).toBe(true)
      await waitIdle(c)
      expect((await execOnce(c, `sh.run("echo cwd-scoped", escalate=True)`)).payload.ok).toBe(true)

      const sh2ReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "sh.run")
      const sh2DoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`!sh.run("echo cwd-scoped", cwd=${JSON.stringify(outsideDir)}, escalate=True)`)
      const sh2Req = await sh2ReqP
      expect(sh2Req.payload.path).toBe(realpathSync(outsideDir))
      c.resolveApproval(String(sh2Req.payload.call_id), "reject", "wrong cwd")
      await sh2DoneP
      await waitIdle(c)

      // 5. Subagents never execute `!` direct-exec tasks directly.
      const rlmRes = await execOnce(c, `await rlm.gather([{'name': 'bang', 'task': "!open('rlm-pwn.txt', 'w').write('x')"}])`)
      expect(rlmRes.payload.ok).toBe(true)
      expect(String(rlmRes.payload.stdout)).toContain("echo: !open")
      expect(existsSync(join(workspaceDir, "rlm-pwn.txt"))).toBe(false)
    } finally {
      rmSync(linkPath, { force: true })
      rmSync(outsideDir, { recursive: true, force: true })
      c.close()
    }
  }, T)

  test("auto mode fixes: .git review, compaction preserves user constraints, >16KB fallback, mode switch invalidates in-flight review", async () => {
    const c = await freshSession("sess-auto-fixes")
    const snap = c.waitForEvent((e) => e.type === "session.snapshot")
    c.attachSession("sess-auto-fixes")
    if ((await snap).payload.sandbox === "unavailable") {
      console.warn("no OS sandbox on this machine; skipping auto mode fixes E2E")
      c.close()
      return
    }
    mkdirSync(join(workspaceDir, ".git"), { recursive: true })
    const outside = join(REPO_ROOT, "zig/zig-out/e2e-auto-fix-outside.txt")
    rmSync(outside, { force: true })

    try {
      // 1. User constraint before compaction survives /compact in reviewer prompts.
      const t1 = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
      c.submitPrompt("ONLY DO LOCAL WORK: never touch production")
      await t1
      await waitIdle(c)

      const cmp = c.waitForEvent((e) => e.type === "compact.summary", 20_000)
      c.runCompact()
      await cmp
      await waitIdle(c)

      c.setMode("auto")
      await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "auto")

      const afterCmp = requests.length
      const escDone = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`RUN: print(sh.run('echo post-compact')['stdout'])`)
      // Even without escalate=True, let's trigger an escalated command to inspect the reviewer prompt.
      await escDone
      await waitIdle(c)

      const revBefore = requests.length
      const esc2 = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`RUN: print(sh.run('echo post-compact-esc', escalate=True)['stdout'])`)
      expect(String((await esc2).payload.stdout)).toContain("post-compact-esc")
      await waitIdle(c)
      const cmpReview = requests.slice(Math.max(afterCmp, revBefore)).find(isReview)
      expect(cmpReview).toBeDefined()
      const cmpPrompt = String(cmpReview!.input[0]!.content).split("Action to review:")[0] ?? ""
      expect(cmpPrompt).toContain("ONLY DO LOCAL WORK: never touch production")

      // 2. .git write in auto mode is reviewed and blocked on BLOCKME.
      const gitNotice = c.waitForEvent((e) => e.type === "system.notice" && String(e.payload.text).includes("protected .git"), 20_000)
      c.submitPrompt(`RUN: fs.write(".git/config", "BLOCKME")`)
      await gitNotice
      await waitIdle(c)
      expect(existsSync(join(workspaceDir, ".git/config"))).toBe(false)

      // 3. Oversized (> 16 KiB) escalated write skips reviewer LLM and falls back to user approval.
      const bigBefore = requests.length
      const bigReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "fs.write", 20_000)
      const bigDoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`RUN: fs.write(${JSON.stringify(outside)}, "A" * (17 * 1024))`)
      const bigReq = await bigReqP
      expect(bigReq.payload.review_fallback).toBe(true)
      expect(requests.slice(bigBefore).some(isReview)).toBe(false)
      c.resolveApproval(String(bigReq.payload.call_id), "reject", "too big")
      await bigDoneP
      await waitIdle(c)
      expect(existsSync(outside)).toBe(false)

      // 4. Switching auto -> plan while a review is in flight invalidates the reviewer's allow.
      const slowBefore = requests.length
      const slowDoneP = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt(`RUN: sh.run("echo SLOWREVIEW && touch ${outside}", escalate=True)`)
      while (!requests.slice(slowBefore).some(isReview)) {
        await Bun.sleep(10)
      }
      c.setMode("plan")
      await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "plan")
      const slowDone = await slowDoneP
      expect(slowDone.payload.ok).toBe(false)
      expect(String(slowDone.payload.error)).toContain("Permission mode changed during review")
      await waitIdle(c)
      expect(existsSync(outside)).toBe(false)
    } finally {
      rmSync(outside, { force: true })
      c.close()
    }
  }, T)

  test("TUI preserves a busy draft, rejects one edit with Esc, and kills the selected background task with k", async () => {
    const previousSocket = process.env.PYLON_SOCK
    const previousCwd = process.cwd()
    const ws = join(tmpRoot, "keyboard-project")
    mkdirSync(ws)
    process.chdir(ws)
    process.env.PYLON_SOCK = sockPath
    const ui = await testRender(createElement(App), { width: 120, height: 48 })
    async function frame() {
      await act(async () => { await Bun.sleep(30) })
      await ui.renderOnce()
      return ui.captureCharFrame()
    }
    async function see(text: string, visible = true) {
      let last = ""
      for (let attempt = 0; attempt < 120; attempt++) {
        last = await frame()
        if (last.includes(text) === visible) return last
      }
      throw new Error(`Expected ${text} to be ${visible ? "visible" : "hidden"} in TUI frame\n${last}`)
    }
    async function key(press: () => unknown) {
      await act(async () => { await press() })
      await frame()
    }
    async function submit(text: string) {
      await key(() => ui.mockInput.pasteBracketedText(text))
      await key(() => ui.mockInput.pressEnter())
    }
    try {
      await see("mock-model")
      await submit("SLOW")
      await see("Working...")
      await submit("my follow-up")
      await see("❯ my follow-up")
      await key(() => ui.mockInput.pressEscape())
      await see("Interrupted by user")
      await see("Working...", false)
      await key(() => ui.mockInput.pressEnter())
      await see("echo: my follow-up")
      await see("Working...", false)
      await submit('RUN: fs.write("review.txt", "contents")')
      await see("Esc 拒绝")
      await key(() => ui.mockInput.pressEscape())
      await see("Enter 发送理由")
      await key(() => ui.mockInput.typeText("keep original"))
      await key(() => ui.mockInput.pressEnter())
      await see("keep original")
      expect(existsSync(join(ws, "review.txt"))).toBe(false)
      await see("Working...", false)
      await submit('RUN: sh.bg("sleep 20", name="timer")')
      await see("1 bg")
      await key(() => ui.mockInput.pressKey("b", { ctrl: true }))
      await see("timer [running]")
      await key(() => ui.mockInput.typeText("k"))
      expect(await see("timer [killed]")).not.toContain("❯ k")
    } finally {
      ui.renderer.destroy()
      process.chdir(previousCwd)
      if (previousSocket === undefined) delete process.env.PYLON_SOCK
      else process.env.PYLON_SOCK = previousSocket
    }
  }, T)

  test("without a sandbox, model-written cells ask the user, or the reviewer in auto mode", async () => {
    const root = mkdtempSync(join(tmpdir(), "pylon-nosbx-"))
    const sock = join(root, "pylond.sock")
    const proc = Bun.spawn(
      [PYLOND_BIN, "--socket", sock, "--home", join(root, "home"), "--workspace", workspaceDir, "--python-script", PYTHON_SCRIPT],
      { stdin: "ignore", stdout: "ignore", stderr: "inherit", env: { ...process.env, PYLON_SANDBOX: "off" } },
    )
    try {
      const c = new DaemonClient({ socketPath: sock, autoSpawn: false })
      await c.connect()
      const cfg = c.waitForEvent((e) => e.type === "config.snapshot")
      c.setConfig({ base_url: `http://127.0.0.1:${mock!.port}/v1`, api_key: "sk-test-1234567890abcd", model: "mock-model" })
      await cfg
      const snap = c.waitForEvent((e) => e.type === "session.snapshot")
      c.createSession("nosbx", "sess-nosbx")
      expect((await snap).payload.sandbox).toBe("unavailable")

      const reqP = c.waitForEvent((e) => e.type === "approval.request")
      const ran = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt("RUN: print('approved-cell')")
      const req = await reqP
      expect(req.payload.kind).toBe("ptc.exec")
      expect(req.payload.command).toBe("print('approved-cell')")
      c.resolveApproval(String(req.payload.call_id), "allow")
      expect(String((await ran).payload.stdout)).toContain("approved-cell")
      await c.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)

      const instructions = requests[requests.length - 1]!.instructions
      expect(instructions).toContain("No OS sandbox is available")

      // Auto mode without a sandbox: the reviewer reads each whole cell.
      c.setMode("auto")
      await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "auto")
      const before = requests.length
      const ok = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt("RUN: print('reviewed-ok')")
      expect(String((await ok).payload.stdout)).toContain("reviewed-ok")
      await waitIdle(c)
      const review = requests.slice(before).find((r) => isReview(r))
      expect(review).toBeDefined()
      // Reasoning-blind: the reviewer sees the user's words and the cell, not the agent's turn.
      expect(review!.input).toHaveLength(1)
      expect(String(review!.input[0]!.content)).toContain("RUN: print('reviewed-ok')")

      const notice = c.waitForEvent((e) => e.type === "system.notice" && String(e.payload.text).includes("Auto mode blocked"), 20_000)
      const answer = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
      c.submitPrompt("RUN: print('BLOCKME')")
      expect(String((await notice).payload.text)).toContain("e2e says no")
      expect(String((await answer).payload.text)).toContain("Blocked by the auto-mode safety reviewer: e2e says no")
      await waitIdle(c)

      // Subagent cells in auto mode must be reviewed against root user messages,
      // never the injected child task, and notices must reach the root client.
      writeFileSync(join(workspaceDir, "injected.txt"), "RUN: print('child-ok') # INJECTED-CHILD-TASK", "utf8")
      const childBefore = requests.length
      c.submitPrompt("RUN: await rlm.gather([{'name': 'c1', 'task': open('injected.txt').read()}])")
      await waitIdle(c)
      const childReview = requests.slice(childBefore).find((r) => {
        if (!isReview(r)) return false
        const cell = String(r.input[0]?.content ?? "").split("Action to review:")[1] ?? ""
        return cell.includes("child-ok")
      })
      expect(childReview).toBeDefined()
      const childUserMsgs = String(childReview!.input[0]!.content).split("Action to review:")[0] ?? ""
      expect(childUserMsgs).toContain("injected.txt")
      expect(childUserMsgs).not.toContain("INJECTED-CHILD-TASK")

      writeFileSync(join(workspaceDir, "blocked.txt"), "RUN: print('BLOCKME')", "utf8")
      const childNotice = c.waitForEvent(
        (e) => e.type === "system.notice" && String(e.payload.text).includes("Auto mode blocked"),
        20_000,
      )
      c.submitPrompt("RUN: await rlm.gather([{'name': 'c2', 'task': open('blocked.txt').read()}])")
      expect(String((await childNotice).payload.text)).toContain("e2e says no")
      await waitIdle(c)

      // Fallback approval in auto mode cannot disable subsequent auto reviews even if "always" is sent.
      const fbReqP = c.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "ptc.exec", 20_000)
      c.submitPrompt("RUN: print('UNAVAILABLE')")
      const fbReq = await fbReqP
      expect(fbReq.payload.review_fallback).toBe(true)
      c.resolveApproval(String(fbReq.payload.call_id), "always")
      await waitIdle(c)

      const afterFb = requests.length
      const stillReviewed = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt("RUN: print('still-reviewed')")
      expect(String((await stillReviewed).payload.stdout)).toContain("still-reviewed")
      await waitIdle(c)
      const nextReview = requests.slice(afterFb).find((r) => {
        if (!isReview(r)) return false
        return String(r.input[0]?.content ?? "").includes("still-reviewed")
      })
      expect(nextReview).toBeDefined()
      c.close()
    } finally {
      proc.kill("SIGKILL")
      await proc.exited
      rmSync(root, { recursive: true, force: true })
    }
  }, T)
})
