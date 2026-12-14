import { cliBinary } from "./helpers/cli"
import { afterAll, beforeAll, describe, expect, test } from "bun:test"
import { existsSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { Terminal } from "@xterm/headless"
import { DaemonClient } from "./helpers/daemon-client"
import type { DaemonEnvelope } from "./helpers/protocol"

const REPO_ROOT = resolve(import.meta.dir, "..")
const bundledSkills = readdirSync(join(REPO_ROOT, "zig/engine/extensibility/harness/bundled"), { withFileTypes: true })
  .filter(entry => entry.isDirectory()).map(entry => entry.name).sort()
const PYLOND_BIN = resolve(REPO_ROOT, "zig/zig-out/bin/pylond")
const PYTHON_SCRIPT = resolve(REPO_ROOT, "python/ptc_worker/runtime.py")
const T = 30_000

// ---------------------------------------------------------------------------
// Scripted mock of the OpenAI Responses streaming API.
// ---------------------------------------------------------------------------

type Item = Record<string, any>
const requests: Array<{ model: string; instructions: string; input: Item[]; tools: boolean }> = []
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

function textEvents(text: string, usage: Partial<typeof completed.response.usage> = completed.response.usage): unknown[] {
  const parts = text.match(/.{1,16}/gs) ?? [""]
  return [...parts.map((delta) => ({ type: "response.output_text.delta", delta })), { type: "response.completed", response: { usage } }]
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
  requests.push({ model: String(body.model ?? ""), instructions: String(body.instructions ?? ""), input, tools: Array.isArray(body.tools) })
  const last = input[input.length - 1] ?? {}
  if (body.tools?.[0]?.name === "review_search") return sse(textEvents(JSON.stringify({ summary: "Reviewed", findings: [] })))
  if (!Array.isArray(body.tools)) {
    if (String(body.instructions).includes("Answer the user's side question")) {
      if (last.content === "side HTTP failure") return new Response("side quota exceeded", { status: 429 })
      if (last.content === "side empty") return sse([completed])
      if (last.content === "side tool") return sse(callEvents(["raise Exception('side tool must never run')"]))
      if (last.content === "side truncated") return sse([{ type: "response.output_text.delta", delta: "unfinished" }])
      return sse(textEvents(`side answer: ${last.content}`), String(last.content).startsWith("slow-side") ? 250 : 0)
    }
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
    if (String(body.instructions).includes("compress")) return sse(textEvents(`SUMMARY of ${input.length - 1} items`, { input_tokens: 23 }))
    return sse(
      textEvents(
        JSON.stringify({
          proposals: [
            {
              kind: "skill",
              name: "e2e-skill",
              reason: "seen in e2e",
              content: "---\nname: e2e-skill\ndescription: Always run the tests.\n---\n# E2E Skill\nAlways run the tests.\n",
            },
          ],
        }),
      ),
    )
  }
  if (input[0]?.content === "LONG_TOOL_TURN") {
    const outputs = input.filter((item) => item.type === "function_call_output")
    if (outputs.length < 41) return sse(callEvents([`print(${outputs.length + 1})`]))
    return sse(textEvents(`Finished after ${outputs.length} tool calls`))
  }
  if (last.type === "function_call_output") {
    const outputs = input.filter((i) => i.type === "function_call_output").slice(-2)
    return sse(textEvents(`DONE: ${outputs.map((o) => String(o.output).replace(/\n/g, " | ")).join(" || ")}`))
  }
  const content = String(last.content ?? "")
  if (content === "zero output usage") return sse(textEvents("zero output", { output_tokens: 0 }))
  if (content === "unreported usage") return sse([
    { type: "response.output_text.delta", delta: "unreported" },
    { type: "response.completed", response: {} },
  ])
  if (content.startsWith("FACTORY_PORT_TEST ")) return sse(callEvents([
    'v = (await rlm.factory.inputs())["n"]',
    'await rlm.factory.emit(total=v); await rlm.factory.emit(label="calculated"); await rlm.factory.emit(total=v+1)',
  ]))
  const run = content.match(/^(?:\[Agent message from [^\]]+\]\n)?RUN:(.*)$/s)
  if (run) return sse(callEvents([run[1]!.trim()]))
  if (content.startsWith("PAR:")) return sse(callEvents(["par_a = 1\nprint('A')", "par_b = 2\nprint('B')"]))
  if (content === "SLOW") return sse(Array.from({ length: 100 }, () => ({ type: "response.output_text.delta", delta: "." })), 100)
  if (content === "SUBTASK: delayed") return sse(textEvents("child-result: SUBTASK: delayed"), 750)
  if (content.startsWith("SUBTASK:")) return sse(textEvents(`child-result: ${content}`))
  return sse(textEvents(`echo: ${content} | history=${input.length}`))
}

/** The auto-mode reviewer's request (the main model's instructions mention the reviewer too). */
function isReview(r: (typeof requests)[number]): boolean {
  return !r.tools && r.instructions.includes("safety reviewer")
}

// ---------------------------------------------------------------------------

const MOCK_MCP_FIXTURE = resolve(REPO_ROOT, "tests/fixtures/mock_mcp_server.ts")

async function withIsolatedDaemon(
  opts: {
    mockPort: number
    configExtra?: Record<string, any>
    projectMcp?: Record<string, any>
    setupFiles?: (ctx: { root: string; home: string; ws: string }) => void
  },
  fn: (ctx: { root: string; home: string; ws: string; sock: string; client: DaemonClient }) => Promise<void>,
): Promise<void> {
  const root = mkdtempSync(join(tmpdir(), "pylon-sm-e2e-"))
  const home = join(root, "home")
  const ws = join(root, "workspace")
  const sock = join(root, "pylond.sock")
  mkdirSync(home, { recursive: true })
  mkdirSync(ws, { recursive: true })
  writeFileSync(
    join(home, "config.json"),
    JSON.stringify(
      {
        base_url: `http://127.0.0.1:${opts.mockPort}/v1`,
        api_key: "sk-test-1234567890abcd",
        model: "mock-model",
        ...(opts.configExtra ?? {}),
      },
      null,
      2,
    ),
    { mode: 0o600 },
  )
  if (opts.projectMcp) {
    writeFileSync(join(ws, ".mcp.json"), JSON.stringify(opts.projectMcp, null, 2), "utf8")
  }
  opts.setupFiles?.({ root, home, ws })

  const proc = Bun.spawn(
    [PYLOND_BIN, "--socket", sock, "--home", home, "--workspace", ws, "--python-script", PYTHON_SCRIPT],
    {
      cwd: REPO_ROOT,
      stdin: "ignore",
      stdout: "ignore",
      stderr: "inherit",
      env: { ...process.env, HOME: root },
    },
  )
  const client = new DaemonClient({ socketPath: sock, homeDir: home, workspace: ws, autoSpawn: false })
  try {
    await client.connect()
    await fn({ root, home, ws, sock, client })
  } finally {
    client.close()
    proc.kill("SIGKILL")
    await proc.exited
    rmSync(root, { recursive: true, force: true })
  }
}

describe("pylond agent daemon E2E", () => {
  let tmpRoot = ""
  let homeDir = ""
  let workspaceDir = ""
  let sockPath = ""
  let daemonProc: ReturnType<typeof Bun.spawn> | null = null
  let mock: ReturnType<typeof Bun.serve> | null = null

  function newClient(onEvent?: (ev: DaemonEnvelope) => void, workspace = workspaceDir): DaemonClient {
    return new DaemonClient({ socketPath: sockPath, homeDir, workspace, autoSpawn: false, onEvent })
  }

  async function freshSession(id: string, onEvent?: (ev: DaemonEnvelope) => void, workspace = workspaceDir): Promise<DaemonClient> {
    const c = newClient(onEvent, workspace)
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
      { cwd: REPO_ROOT, stdin: "ignore", stdout: "ignore", stderr: "inherit", env: { ...process.env, HOME: tmpRoot } },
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

  test("assembled instructions, side question, patch review and focused compaction use the daemon", async () => {
    const workspace = mkdtempSync(join(tmpRoot, "review-"))
    writeFileSync(join(workspace, "AGENTS.md"), "E2E-AGENTS-MARKER")
    const c = await freshSession("sess-inspect", undefined, workspace)
    try {
      const instructions = c.waitForEvent(e => e.type === "prompt.instructions")
      c.send("prompt.inspect")
      expect((await instructions).payload.text).toContain("E2E-AGENTS-MARKER")
      const promptDone = waitIdle(c)
      c.submitPrompt("ordinary turn")
      await promptDone
      const before = requests.length
      const git = Bun.spawnSync(["git", "init", "-q"], { cwd: workspace })
      expect(git.exitCode).toBe(0)
      for (const [cmd, text] of [["consult.ask", "ephemeral question"], ["review.run", "isolated patch"]] as const) {
        const answer = c.waitForEvent(e => e.type === (cmd === "review.run" ? "review.result" : "consult.answer"))
        const idle = cmd === "review.run" ? waitIdle(c) : undefined
        c.send(cmd, cmd === "review.run" ? { target: "uncommitted", focus: text } : { text })
        await Promise.all([answer, idle])
      }
      expect(requests[before]!.input.at(-1)?.content).toEqual("ephemeral question")
      expect(requests[before]!.input[0]?.content).toEqual("ordinary turn")
      expect(requests[before + 1]!.input).toHaveLength(1)
      expect(requests[before + 1]!.input[0]?.content).toContain("isolated patch\n\nUntracked files")
      expect(requests[before + 1]!.tools).toBe(true)
      const compact = waitIdle(c)
      c.send("compact.run", { focus: "retain paths" })
      await compact
      expect(requests.at(-1)!.input.at(-1)?.content).toEqual("retain paths")
      expect(JSON.stringify(requests.at(-1)!.input)).not.toContain("ephemeral question")
    } finally { c.close() }
  }, T)

  test("busy main turns retain their approvals and journal while each client follows up privately", async () => {
    const id = "sess-side-private"
    const c = await freshSession(id)
    const peerEvents: DaemonEnvelope[] = []
    const peer = newClient(e => peerEvents.push(e))
    const ask = async (client: DaemonClient, text: string, expected = "consult.answer") => {
      const reply = client.waitForEvent(e => e.type === "consult.answer" || e.type === "consult.error")
      client.send("consult.ask", { text })
      const e = await reply
      expect(e.type).toBe(expected)
      expect(e.seq).toBe(0)
      expect(e.session_id).toBe(id)
      return String(e.payload.text)
    }
    const journal = join(homeDir, "sessions", id + ".jsonl")
    try {
      await peer.connect()
      const snap = peer.waitForEvent(e => e.type === "session.snapshot")
      peer.attachSession(id)
      await snap
      const approval = c.waitForEvent(e => e.type === "approval.request")
      c.submitPrompt('RUN: fs.write("btw-test.txt", "main")')
      const call = await approval
      const before = readFileSync(journal, "utf8")
      const from = requests.length
      expect(await ask(c, "private one")).toBe("side answer: private one")
      expect(await ask(c, "private two")).toBe("side answer: private two")
      expect(requests[from + 1]!.input.slice(-3)).toEqual([
        { role: "user", content: "private one" }, { role: "assistant", content: "side answer: private one" },
        { role: "user", content: "private two" },
      ])
      expect(requests[from]!.tools).toBe(false)
      expect(requests[from]!.input.some(i => i.content?.includes("btw-test.txt"))).toBe(true)
      expect(requests[from]!.input.some(i => i.type === "function_call")).toBe(false)
      expect(peerEvents.some(e => e.type.startsWith("consult."))).toBe(false)
      await ask(peer, "peer question")
      expect(JSON.stringify(requests.at(-1)!.input)).not.toContain("private one")
      for (const [question, reason] of [["side HTTP failure", "side quota exceeded"], ["side empty", "empty"], ["side tool", "tool"], ["side truncated", "before the response completed"]] as const) {
        expect(await ask(c, question, "consult.error")).toContain(reason)
      }
      await ask(c, "after errors")
      const context = JSON.stringify(requests.at(-1)!.input)
      expect(context).toContain("private two")
      expect(context).not.toMatch(/side HTTP failure|side empty|side truncated|side tool|peer question/)
      expect(readFileSync(journal, "utf8")).toBe(before)
      expect(peerEvents.some(e => e.type === "error" || e.type === "daemon.status" && e.payload.state === "idle")).toBe(false)
      const cleared = c.waitForEvent(e => e.type === "consult.cleared")
      c.send("consult.clear")
      await cleared
      await ask(c, "after clear")
      expect(JSON.stringify(requests.at(-1)!.input)).not.toContain("private one")
      await ask(peer, "peer follow-up")
      expect(JSON.stringify(requests.at(-1)!.input)).toContain("peer question")
      const done = c.waitForEvent(e => e.type === "ptc.exec_end")
      const idle = waitIdle(c)
      c.resolveApproval(call.payload.call_id, "reject", "main approval still pending")
      expect((await done).payload.error).toContain("main approval still pending")
      await idle
      expect(readFileSync(journal, "utf8")).not.toMatch(/private one|peer question|side quota exceeded/)
    } finally { peer.close(); c.close() }
  }, T)

  test("side cancel, clear, session change and main interrupt have independent lifetimes", async () => {
    const seen: DaemonEnvelope[] = []
    const c = await freshSession("sess-side-cancel", e => seen.push(e))
    async function slow(text: string) {
      c.send("consult.ask", { text })
      for (let i = 0; i < 100; i++) {
        if (requests.some(r => r.input.at(-1)?.content === text)) return
        await Bun.sleep(20)
      }
      throw Error("Side provider did not receive " + text)
    }
    async function command(name: string, response: string, payload = {}) {
      const pending = c.waitForEvent(e => e.type === response)
      c.send(name, payload)
      return pending
    }
    try {
      const running = c.waitForEvent(e => e.type === "llm.text_delta")
      c.submitPrompt("SLOW")
      await running
      await command("consult.ask", "consult.answer", { text: "keep me" })
      await slow("slow-side cancelled")
      expect((await command("consult.ask", "consult.error", { text: "overlap" })).payload.text).toContain("running")
      await command("consult.cancel", "consult.cancelled")
      await slow("slow-side survives main interrupt")
      const answer = c.waitForEvent(e => e.type === "consult.answer")
      const idle = waitIdle(c)
      c.interruptStream()
      await idle
      expect((await answer).payload.text).toContain("survives main interrupt")
      expect(requests.at(-1)!.input.some(i => i.content === "keep me")).toBe(true)
      await slow("slow-side cleared")
      await command("consult.clear", "consult.cleared")
      await command("consult.ask", "consult.answer", { text: "fresh question" })
      expect(JSON.stringify(requests.at(-1)!.input)).not.toMatch(/keep me|slow-side/)
      await slow("slow-side old session")
      await command("session.create", "session.snapshot", { session_id: "sess-side-new" })
      await command("consult.ask", "consult.answer", { text: "new session" })
      expect(requests.at(-1)!.input).toEqual([{ role: "user", content: "new session" }])
      expect(seen.some(e => e.type === "consult.answer" && /cancelled|cleared|old session/.test(e.payload.text))).toBe(false)
    } finally { c.close() }
  }, T)

  test("a turn continues past 40 model steps and delivers its final answer", async () => {
    const c = await freshSession("sess-long-loop")
    try {
      const result = c.waitForEvent((e) => e.type === "llm.text_done" || e.type === "error", 20_000)
      const idle = waitIdle(c)
      c.submitPrompt("LONG_TOOL_TURN")
      const [event] = await Promise.all([result, idle])
      expect(event.payload.text ?? event.payload.message).toBe("Finished after 41 tool calls")
      expect(event.type).toBe("llm.text_done")
    } finally {
      c.close()
    }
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

  test("async edit requires a current read and still goes through host policy", async () => {
    const c = await freshSession("sess-checked-edit")
    try {
      const target = join(workspaceDir, "edit-fixture.txt")
      writeFileSync(target, "first")
      const modify = 'await edit(path="edit-fixture.txt", old_str="first", new_str="second")'
      expect(String((await execOnce(c, modify)).payload.error)).toContain("Read edit-fixture.txt before editing")
      await execOnce(c, 'fs.read("edit-fixture.txt")')
      writeFileSync(target, "first and editor input")
      expect(String((await execOnce(c, modify)).payload.error)).toContain("changed on disk")
      expect(readFileSync(target, "utf8")).toBe("first and editor input")
      c.setMode("auto_edit")
      const edit = await execOnce(c, 'from pathlib import Path\nPath("edit-fixture.txt").read_text()\n' + modify)
      expect(edit.payload.error || edit.payload.ok).toBe(true)
      expect(readFileSync(target, "utf8")).toBe("second and editor input")
      const next = await execOnce(c, 'await edit("edit-fixture.txt", "second", "third")')
      expect(next.payload.ok).toBe(true)
      c.setMode("plan")
      const denied = await execOnce(c, 'fs.read("edit-fixture.txt")\nawait edit("edit-fixture.txt", "third", "fourth")')
      expect(String(denied.payload.error)).toContain("Blocked by permission mode")
      expect(readFileSync(target, "utf8")).toBe("third and editor input")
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
    const b = newClient(undefined, bDir)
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
    expect(r.payload.spawned_subagents).toBe(2)
    expect(String(r.payload.stdout)).toContain("child-result: SUBTASK: alpha")
    expect(String(r.payload.stdout)).toContain("child-result: SUBTASK: beta")
    const nodes = (await tree).payload.nodes as any[]
    expect(nodes.map((n) => n.name)).toContain("beta")
    expect(nodes[0].session_id).toMatch(/^sess-rlm-sub/)

    const bgDone = c.waitForEvent((e) => e.type === "bg.task_done", 20_000)
    const spawn = await execOnce(c, `h = await rlm.spawn("SUBTASK: audit", name="bg-audit")\nh["status"]`)
    expect(spawn.payload.ok).toBe(true)
    expect(spawn.payload.spawned_subagents).toBe(1)
    const done = await bgDone
    expect(done.payload.name).toBe("bg-audit")
    expect(done.payload.status).toBe("done")
    expect(String(done.payload.result)).toContain("child-result")

    const empty = await execOnce(c, "await rlm.gather([])")
    expect(empty.payload.spawned_subagents).toBe(0)
    const partial = await execOnce(c, `await rlm.gather(["SUBTASK: gamma"])
raise ValueError("after spawn")`)
    expect(partial.payload.ok).toBe(false)
    expect(partial.payload.spawned_subagents).toBe(1)
    c.close()
  }, T)

  test("all four parent slots can wait for nested gather without starving the leaves", async () => {
    const c = await freshSession("sess-nested-capacity")
    try {
      const tasks = Array.from({ length: 4 }, (_, i) => 'RUN: await rlm.gather(["SUBTASK: leaf' + i + '"])')
      const result = await execOnce(c, "await rlm.gather(" + JSON.stringify(tasks) + ")")
      expect(result.payload.ok).toBe(true)
      for (let i = 0; i < tasks.length; i++) expect(result.payload.stdout).toContain("child-result: SUBTASK: leaf" + i)
    } finally {
      c.close()
    }
  }, T)

  test("the root receives a nested subagent's activity once, with its own session ID", async () => {
    const events: DaemonEnvelope[] = []
    const root = "sess-rlm-nested"
    const c = await freshSession(root, event => events.push(event))
    try {
      const task = 'RUN: await rlm.gather([{"task": "SUBTASK: leaf", "name": "leaf"}])'
      const result = await execOnce(c, `await rlm.gather([{"task": ${JSON.stringify(task)}, "name": "branch"}])`)
      expect(result.payload.ok).toBe(true)
      expect(result.payload.spawned_subagents).toBe(1)
      const tree = events.findLast(event => event.type === "rlm.tree_update")
      const nodes = tree?.payload.nodes as Array<{ name: string; session_id: string; parent_session_id: string }>
      const branch = nodes.find(node => node.name === "branch")!
      const leaf = nodes.find(node => node.name === "leaf")!
      expect(branch.parent_session_id).toBe(root)
      expect(leaf.parent_session_id).toBe(branch.session_id)
      const leafEvents = events.filter(event => event.type === "rlm.child_event" && event.payload.session_id === leaf.session_id)
      expect(leafEvents.map(event => event.payload.line)).toEqual(["[llm.text_done] child-result: SUBTASK: leaf"])
    } finally {
      c.close()
    }
  }, T)

  async function readRlmRows(c: DaemonClient, expression: string): Promise<Item[]> {
    const ev = await execOnce(c, `import json\nprint(json.dumps(${expression}))`)
    expect(ev.payload.ok).toBe(true)
    return JSON.parse(String(ev.payload.stdout))
  }

  test("RLM collect returns partial results at the deadline and completed results on a later wait", async () => {
    const c = await freshSession("sess-collect")
    try {
      const ev = await execOnce(c, `import json, time
fast = await rlm.spawn("SUBTASK: ready", background=False)
slow = await rlm.spawn("SUBTASK: delayed")
started = time.monotonic()
rows = await rlm.collect([slow['id'], fast['id'], slow['id']], timeout_ms=100)
print(json.dumps([slow['id'], fast['id'], rows, time.monotonic() - started]))`)
      expect(ev.payload.ok).toBe(true)
      const [slowId, fastId, rows, elapsed] = JSON.parse(String(ev.payload.stdout))
      expect(elapsed).toBeGreaterThanOrEqual(0.09)
      expect(rows.map((r: Item) => r.id)).toEqual([slowId, fastId])
      expect(["queued", "running"]).toContain(rows[0].status)
      expect(rows[1]).toMatchObject({ status: "done", ok: true, result: "child-result: SUBTASK: ready" })
      expect(await readRlmRows(c, "await rlm.collect([])")).toEqual([])
      const completed = await readRlmRows(c, "await rlm.collect(timeout_ms=15000)")
      expect(completed.map((r) => r.id)).toEqual([fastId, slowId])
      expect(completed.find((r) => r.id === slowId)).toMatchObject({ status: "done", ok: true, result: "child-result: SUBTASK: delayed" })
    } finally {
      c.close()
    }
  }, T)

  test("local Factory runs a typed fan-out and join through real child kernels", async () => {
    const c = await freshSession("sess-local-factory")
    try {
      const dir = join(workspaceDir, "calc-machine")
      mkdirSync(dir)
      writeFileSync(join(dir, "calc.md"), "FACTORY_PORT_TEST {{n}}")
      writeFileSync(join(dir, "final.md"), "Summarize {{left}} and {{right}} ({{label}}).")
      writeFileSync(join(dir, "machine.toml"), `format = 1
name = "calc"
version = 1
description = "Two producers and a join"
[params]
n = { type = "int" }
[run]
max_parallel = 2
[states.left]
agent = { prompt = "calc.md" }
entry = true
outputs = { total = "int", label = "text" }
next = "summary"
[states.right]
agent = { prompt = "calc.md" }
entry = true
outputs = { total = "int", label = "text" }
next = "summary"
[states.summary]
agent = { prompt = "final.md" }
join = ["left", "right"]
inputs = { left = "left.total", right = "right.total", label = "left.label" }
`)
      const [validation, result] = await readRlmRows(c, '[rlm.factory.validate("calc-machine"), await rlm.factory.run("calc-machine", params={"n": 41})]')
      expect(validation).toMatchObject({ name: "calc", required_params: ["n"] })
      expect(result).toMatchObject({ status: "done", children: 3, transitions: 1 })
      for (const id of ["left", "right"]) {
        expect(result!.states[id]).toMatchObject({ status: "done", outputs: { total: 42, label: "calculated" } })
      }
      expect(result!.states.summary.result).toContain("Summarize 42 and 42 (calculated).")
      const outside = await execOnce(c, "await rlm.factory.emit(total=0)")
      expect(outside.payload.ok).toBe(false)
      expect(String(outside.payload.error)).toContain("NotFactoryChild")
    } finally {
      c.close()
    }
  }, T)

  test("local Factory returns a live handle on wall-time expiry and leaves its successor pending", async () => {
    const c = await freshSession("sess-local-factory-budget")
    try {
      const dir = join(workspaceDir, "timed-machine")
      mkdirSync(dir)
      writeFileSync(join(dir, "slow.md"), "SUBTASK: delayed")
      writeFileSync(join(dir, "next.md"), "SUBTASK: unscheduled")
      writeFileSync(join(dir, "machine.toml"), `format = 1
name = "timed"
version = 1
description = "Bound admissions"
[run]
budget = "1s"
[states.slow]
entry = true
agent = { prompt = "slow.md" }
next = "finish"
[states.finish]
agent = { prompt = "next.md" }
`)
      const [run] = await readRlmRows(c, '[await rlm.factory.run("timed-machine")]')
      expect(run).toMatchObject({ status: "budget_exceeded", reason: "run.budget", children: 1,
        states: { slow: { status: "active" }, finish: { status: "pending" } } })
      const rows = await readRlmRows(c, "await rlm.collect(timeout_ms=15000)")
      expect(rows).toHaveLength(1)
      expect(rows[0]).toMatchObject({ id: run!.states.slow.id, status: "done", result: "child-result: SUBTASK: delayed" })
    } finally {
      c.close()
    }
  }, T)

  test("RLM queues busy follow-ups in order and wakes the same completed child", async () => {
    const c = await freshSession("sess-rlm-followups")
    try {
      const event = await execOnce(c, `import json
child = await rlm.spawn("SUBTASK: delayed")
tid = child["id"]
receipts = [await rlm.send(tid, msg) for msg in ["first", "second"]]
[drained] = await rlm.collect([tid], timeout_ms=15000)
resumed = await rlm.send(tid, "third")
latest = await rlm.wait(tid)
history = await rlm.messages(task_id=tid, role="user")
print(json.dumps([child, receipts, drained, resumed, latest, history]))`)
      expect(event.payload.ok).toBe(true)
      const [child, receipts, drained, resumed, latest, history] = JSON.parse(String(event.payload.stdout))
      const receipt = { delivery: "queued", session_id: child.session_id }
      expect(receipts).toEqual([receipt, receipt])
      expect(resumed).toEqual(receipt)
      expect(drained).toMatchObject({ id: child.id, status: "done", session_id: child.session_id })
      expect(drained.result).toContain("second")
      expect(latest).toMatchObject({ id: child.id, status: "done", session_id: child.session_id })
      expect(latest.result).toContain("third")
      expect(history.map((row: Item) => row.text)).toEqual(["SUBTASK: delayed",
        ...["first", "second", "third"].map(msg => `[Agent message from sess-rlm-followups]\n${msg}`)])
    } finally {
      c.close()
    }
  }, T)

  test("RLM family messaging scopes recipients and drains only the addressed root inbox", async () => {
    const c = await freshSession("sess-rlm-family")
    const other = await freshSession("sess-rlm-unrelated")
    try {
      const [target] = await readRlmRows(c, '[await rlm.spawn("SUBTASK: target", background=False)]')
      const code = `peers = await rlm.agents()
sibling = next(p for p in peers if p["relationship"] == "sibling")
await rlm.send(sibling["id"], "sibling update")
await rlm.send("parent", "report one")
await rlm.send("parent", "report two")
print([p["relationship"] for p in peers])`
      const [sender] = await readRlmRows(c, `[await rlm.spawn(${JSON.stringify(`RUN: ${code}`)}, background=False)]`)
      expect(sender!.result).toContain("['parent', 'sibling']")
      const [answer] = await readRlmRows(c, `[await rlm.wait(${JSON.stringify(target!.id)})]`)
      expect(answer!.result).toContain(`[Agent message from ${sender!.session_id}]\nsibling update`)
      expect(await readRlmRows(other, "await rlm.agents()")).toEqual([])
      expect(await readRlmRows(other, "await rlm.inbox()")).toEqual([])
      expect(await readRlmRows(c, "await rlm.inbox()")).toEqual(
        ["report one", "report two"].map(message => ({ message, sender_session_id: sender!.session_id })))
      expect(await readRlmRows(c, "await rlm.inbox()")).toEqual([])
      const foreign = await execOnce(other, `await rlm.send(${JSON.stringify(target!.id)}, "foreign")`)
      expect(foreign.payload.ok).toBe(false)
      expect(String(foreign.payload.error)).toContain("UnknownTask")
    } finally {
      c.close()
      other.close()
    }
  }, T)

  test("RLM follow-ups use the current root policy and killing a child discards queued work", async () => {
    const c = await freshSession("sess-rlm-policy")
    try {
      const [child] = await readRlmRows(c, '[await rlm.spawn("SUBTASK: ready", background=False)]')
      const changed = c.waitForEvent(e => e.type === "mode.changed" && e.payload.mode === "plan")
      c.setMode("plan")
      await changed
      const code = 'RUN: edit.create("followup-write.txt", "x")'
      const [, result] = await readRlmRows(c, `[await rlm.send(${JSON.stringify(child!.id)}, ${JSON.stringify(code)}), await rlm.wait(${JSON.stringify(child!.id)})]`)
      expect(result!.result).toContain("Blocked by permission mode 'plan'")
      expect(existsSync(join(workspaceDir, "followup-write.txt"))).toBe(false)

      const [slow] = await readRlmRows(c, '[slow := await rlm.spawn("SLOW"), await rlm.send(slow["id"], "discard me")]')
      const done = c.waitForEvent(e => e.type === "bg.task_done" && e.payload.id === slow!.id)
      c.killBgTask(slow!.id)
      expect((await done).payload.status).toBe("killed")
      const history = await readRlmRows(c, 'await rlm.messages(task_id=slow["id"], role="user")')
      expect(history.map(row => row.text)).not.toContainEqual(expect.stringContaining("discard me"))
      const retry = await execOnce(c, 'await rlm.send(slow["id"], "again")')
      expect(retry.payload.ok).toBe(false)
      expect(String(retry.payload.error)).toContain("TaskClosed")
    } finally {
      c.close()
    }
  }, T)

  test("RLM rejects malformed selections and handles belonging to another parent", async () => {
    const owner = await freshSession("sess-rlm-owner")
    const outsider = await freshSession("sess-rlm-outsider")
    try {
      const [child] = await readRlmRows(owner, '[await rlm.spawn("SUBTASK: private", background=False)]')
      const foreign = JSON.stringify(child!.id)
      const siblingCode = `await rlm.messages(task_id=${foreign})`
      const [sibling] = await readRlmRows(owner, `[await rlm.spawn(${JSON.stringify(`RUN: ${siblingCode}`)}, background=False)]`)
      expect(sibling!.result).toContain("UnknownTask")
      const [shell] = await readRlmRows(owner, '[sh.bg("echo ready")]')
      const shellId = JSON.stringify(shell!.id)
      expect(await readRlmRows(outsider, "await rlm.collect()")).toEqual([])
      for (const [client, code, error] of [
        [owner, `await rlm.collect([${shellId}])`, "UnknownTask"],
        [owner, `await rlm.messages(task_id=${shellId})`, "UnknownTask"],
        [owner, "await rlm.collect([123])", "InvalidTaskId"],
        [owner, "await rlm.collect(timeout_ms=-1)", "InvalidTimeout"],
        [owner, 'await rlm.messages(role="unknown")', "InvalidRole"],
        [owner, `await rlm.collect([${foreign}, 'unknown-child'])`, "UnknownTask"],
        [outsider, `await rlm.collect([${foreign}])`, "UnknownTask"],
        [outsider, `await rlm.messages(task_id=${foreign})`, "UnknownTask"],
      ] as const) {
        const ev = await execOnce(client, code)
        expect(ev.payload.ok).toBe(false)
        expect(String(ev.payload.error)).toContain(error)
      }
    } finally {
      owner.close()
      outsider.close()
    }
  }, T)

  test("interrupt releases a pending RLM collect and the parent can execute another cell", async () => {
    const c = await freshSession("sess-rlm-interrupt")
    try {
      expect((await execOnce(c, 'child = await rlm.spawn("SLOW")')).payload.ok).toBe(true)
      const started = c.waitForEvent((e) => e.type === "ptc.exec_start")
      const ended = c.waitForEvent((e) => e.type === "ptc.exec_end", 5_000)
      const idle = waitIdle(c)
      c.submitPrompt("!await rlm.collect([child['id']], timeout_ms=60000)")
      await started
      await Bun.sleep(150)
      c.interruptStream()
      const ev = await ended
      expect(ev.payload.ok).toBe(false)
      expect(String(ev.payload.error)).toMatch(/interrupt|cancel/i)
      await idle
      expect((await execOnce(c, "21 * 2")).payload.stdout).toBe("42\n")
    } finally {
      c.close()
    }
  }, T)

  test("RLM messages pairs each session's Python call with its own model-visible output", async () => {
    const c = await freshSession("sess-rlm-evidence")
    try {
      const before = requests.length
      const parentCode = "print(17 * 19)"
      const childCode = "print(23 * 29)"
      const idle = waitIdle(c)
      c.submitPrompt(`RUN: ${parentCode}`)
      await idle
      const [child] = await readRlmRows(c, `[await rlm.spawn("RUN: ${childCode}", background=False)]`)
      expect(child!.status).toBe("done")
      const parentRows = await readRlmRows(c, "await rlm.messages()")
      const childRows = await readRlmRows(c, `await rlm.messages(task_id=${JSON.stringify(child!.id)})`)
      for (const [rows, code, answer] of [[parentRows, parentCode, "323"], [childRows, childCode, "667"]] as const) {
        const prompt = `RUN: ${code}`
        const modelInput = requests.slice(before).find((r) => r.input.some((i) => i.content === prompt)
          && r.input.at(-1)?.type === "function_call_output")!.input
        const call = modelInput.find((i) => i.type === "function_call")!
        expect(call.call_id).toMatch(/^call_\d+$/)
        expect(rows.map((r) => [r.role, r.kind])).toEqual([
          ["user", "message"], ["assistant", "function_call"], ["tool", "function_call_output"], ["assistant", "message"],
        ])
        expect(rows[0]!.text).toBe(prompt)
        expect(rows[1]!.call_id).toBe(call.call_id)
        expect(rows[1]!.text).toBe(`${call.name}(${call.arguments})`)
        expect(rows[2]).toMatchObject({ call_id: call.call_id, text: modelInput.at(-1)!.output })
        expect(rows[2]!.text).toContain(answer)
        expect(rows[3]!.text).toBe(`DONE: ${modelInput.at(-1)!.output.replace(/\n/g, " | ")}`)
      }
    } finally {
      c.close()
    }
  }, T)

  test("RLM messages pages the selected role across compaction and follows undo and redo", async () => {
    const c = await freshSession("sess-rlm-branch")
    try {
      for (const prompt of ["rlm first", "rlm second"]) {
        const idle = waitIdle(c)
        c.submitPrompt(prompt)
        await idle
      }
      const summary = c.waitForEvent((e) => e.type === "compact.summary")
      const compactIdle = waitIdle(c)
      c.runCompact()
      const summaryText = (await summary).payload.summary
      await compactIdle
      const idle = waitIdle(c)
      c.submitPrompt("rlm third")
      await idle
      const page = await readRlmRows(c, 'await rlm.messages(role="user", start=-2, limit=1)')
      expect(page.map((r) => r.text)).toEqual(["rlm second"])
      expect(await readRlmRows(c, 'await rlm.messages(role="user", start=3)')).toEqual([])

      const listed = c.waitForEvent((e) => e.type === "turn.list_result")
      c.listTurns()
      const turns = (await listed).payload.items as Array<{ id: number; label: string }>
      const second = turns.find((t) => t.label === "rlm second")!
      async function restore(op: "undo" | "redo") {
        const result = c.waitForEvent((e) => e.type === "session.restore_result" && e.payload.op === op)
        const idle = waitIdle(c)
        if (op === "undo") c.undo(second.id, false)
        else c.redo()
        await result
        await idle
      }
      await restore("undo")
      await restore("redo")
      const redone = await readRlmRows(c, "await rlm.messages(start=0, limit=20)")
      expect(redone.filter((r) => r.role === "user").map((r) => r.text)).toEqual(["rlm first", "rlm second", "rlm third"])
      expect(redone.find((r) => r.kind === "compaction")).toMatchObject({ role: "developer", text: summaryText })
      expect(redone.at(-1)).toMatchObject({ role: "developer", kind: "notice" })

      await restore("undo")
      const undone = await readRlmRows(c, "await rlm.messages()")
      expect(undone.filter((r) => r.role === "user").map((r) => r.text)).toEqual(["rlm first"])
      expect(undone.some((r) => r.kind === "compaction")).toBe(false)
      expect(undone.at(-1)).toMatchObject({ role: "developer", kind: "notice" })
    } finally {
      c.close()
    }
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
    expect(replayed).toContain("approval.resolved")
    r.close()
    c.close()
  }, T)

  test("/compact restarts history from a model summary", async () => {
    const c = await freshSession("sess-compact")
    const first = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    c.submitPrompt("zero output usage")
    await first
    await waitIdle(c)
    const summary = c.waitForEvent((e) => e.type === "compact.summary", 20_000)
    c.runCompact()
    expect(String((await summary).payload.summary)).toContain("SUMMARY of 2 items")
    await waitIdle(c)
    const next = c.waitForEvent((e) => e.type === "llm.text_done", 20_000)
    const idle = waitIdle(c)
    c.submitPrompt("unreported usage")
    expect(String((await next).payload.text)).toBe("unreported")
    await idle
    expect(requests.at(-1)!.input).toHaveLength(2)
    const trace = c.waitForEvent(e => e.type === "session.trace_result")
    c.send("session.trace", { session_id: "sess-compact" })
    const rows: Item[] = (await trace).payload.entries
    const usage = rows.filter(row => row.type === "usage").map(({ type, id, parent_id, ts_ms, ...tokens }) => tokens)
    expect(usage).toEqual([{ output_tokens: 0 }, { input_tokens: 23 }, {}])
    const snapshot = c.waitForEvent(e => e.type === "session.snapshot")
    c.send("session.inspect")
    expect((await snapshot).payload.total_tokens).toBe(23)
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

    const upd = c.waitForEvent((e) => e.type === "skills.state")
    c.applyRefine(proposals[0]!.id)
    expect((await upd).payload.skills_count).toBe(bundledSkills.length + 1)
    expect(readFileSync(proposals[0]!.target, "utf8")).toContain("Always run the tests")
    const revisions = c.waitForEvent(e => e.type === "refine.revisions")
    c.send("refine.history")
    const revision = (await revisions).payload.revisions[0]
    const applied = readFileSync(revision.target, "utf8")
    writeFileSync(revision.target, "manual edit")
    const refused = c.waitForEvent(e => e.type === "error")
    c.send("refine.rollback", { id: revision.id })
    expect((await refused).payload.message).toContain("TargetChanged")
    expect(readFileSync(revision.target, "utf8")).toBe("manual edit")
    writeFileSync(revision.target, applied)
    const rolled = c.waitForEvent(e => e.type === "refine.revisions")
    c.send("refine.rollback", { id: revision.id })
    expect((await rolled).payload.revisions[0].restored).toBe(true)
    expect(existsSync(revision.target)).toBe(false)
    rmSync(join(workspaceDir, ".pylon"), { recursive: true, force: true })
    c.close()
  }, T)

  test("pasted images reach the model with their caption and automatic compaction uses the daemon history budget", async () => {
    const client = await freshSession("sess-image")
    try {
      const image = `data:image/png;base64,${"AAAA".repeat(110_000)}`
      const done = waitIdle(client)
      client.submitPrompt("Describe the screenshot", [image])
      await done
      expect(requests.at(-1)?.input.at(-1)?.content).toEqual([
        { type: "input_text", text: "Describe the screenshot" },
        { type: "input_image", image_url: image },
      ])

      const snapshot = client.waitForEvent(e => e.type === "session.snapshot")
      client.send("session.inspect")
      const { history_bytes, compact_threshold } = (await snapshot).payload
      expect(history_bytes).toBeLessThan(compact_threshold)
      const text = "x".repeat(compact_threshold)
      const compacted = waitIdle(client)
      client.submitPrompt(text)
      await compacted

      const trace = client.waitForEvent(e => e.type === "session.trace_result")
      client.send("session.trace", { session_id: "sess-image" })
      const entries: Item[] = (await trace).payload.entries
      const rows = entries.filter(row => row.type === "compaction")
      expect(rows).toHaveLength(1)
      expect(rows[0]).toMatchObject({
        trigger: "automatic",
        before_items: 3,
        before_bytes: history_bytes + Buffer.byteLength(JSON.stringify({ role: "user", content: text })),
        threshold_bytes: compact_threshold,
        after_bytes: Buffer.byteLength(JSON.stringify(requests.at(-1)!.input[0])),
        summary_input_tokens: 23,
      })
      expect(rows[0]).not.toHaveProperty("focus")
      expect(rows[0]).not.toHaveProperty("summary_output_tokens")
    } finally {
      client.close()
    }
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

  test("/config discovers provider models and applies the selected reasoning effort", async () => {
    const submitted: Item[] = []
    const provider = Bun.serve({ port: 0, async fetch(req) {
      const path = new URL(req.url).pathname
      if (path === "/draft/models") {
        return Response.json({ data: [{ id: req.headers.has("authorization") ? "unexpected-key" : "public-model" }] })
      }
      if (path === "/redirect/models") return Response.redirect(new URL("/draft/models", req.url))
      if (path === "/v1/models" && req.method === "GET") {
        if (req.headers.get("authorization") !== "Bearer fixture-key") return new Response(null, { status: 401 })
        return Response.json({ data: [
          { id: "fixture-model-1", reasoning_levels: ["low", "high"] },
          { id: "fixture-model-2", supported_reasoning_levels: [{ effort: "max" }, { effort: "ultra" }] },
          { id: "no-reasoning", reasoning: false },
        ] })
      }
      if (path === "/v1/responses" && req.method === "POST") {
        submitted.push(await req.json() as Item)
        return sse(textEvents("ok"))
      }
      return new Response(null, { status: 404 })
    } })
    try {
      await withIsolatedDaemon({ mockPort: Number(provider.port), configExtra: { api_key: "fixture-key" } }, async ({ client, home }) => {
        async function discover(request_id: string, api_key?: string, base_url?: string) {
          const reply = client.waitForEvent((e) => e.type === "config.models.result" && e.payload.request_id === request_id)
          client.listModels({ request_id, api_key, base_url })
          return (await reply).payload
        }
        const listing = await discover("saved-key")
        expect(listing.models).toEqual(["fixture-model-1", "fixture-model-2", "no-reasoning"])
        expect(listing.reasoning_levels).toEqual({
          "fixture-model-1": ["low", "high"], "fixture-model-2": ["max", "ultra"], "no-reasoning": [],
        })
        const root = `http://127.0.0.1:${provider.port}`
        expect((await discover("public", undefined, `${root}/draft`)).models).toEqual(["public-model"])
        expect((await discover("redirect", "draft-key", `${root}/redirect`)).error).toBeTruthy()
        const denied = await discover("draft-key", "wrong-key")
        expect(denied.error).toBeTruthy()
        expect(JSON.stringify(denied)).not.toContain("wrong-key")
        const attached = client.waitForEvent((e) => e.type === "session.snapshot")
        client.createSession("Model picker", "model-picker-test")
        await attached
        for (const effort of ["max", "ultra", "default"]) {
          const ack = client.waitForEvent((e) => e.type === "config.snapshot")
          client.setConfig({ model: "fixture-model-2", reasoning_effort: effort })
          expect((await ack).payload.reasoning_effort).toBe(effort)
          const idle = waitIdle(client)
          client.submitPrompt("check model selection")
          await idle
          expect(submitted.at(-1)?.model).toBe("fixture-model-2")
          expect(submitted.at(-1)?.reasoning).toEqual(effort === "default" ? undefined : effort === "none" ? { effort } : { effort, summary: "auto" })
          expect(JSON.parse(readFileSync(join(home, "config.json"), "utf8")).reasoning_effort).toBe(effort)
        }
        const changed = client.waitForEvent((e) => e.type === "config.snapshot")
        client.setConfig({ base_url: `${root}/draft` })
        expect((await changed).payload.has_api_key).toBe(false)
        expect(JSON.parse(readFileSync(join(home, "config.json"), "utf8")).api_key).toBe("")
      })
    } finally {
      provider.stop(true)
    }
  }, T)

  test("update installs latest before restarting the daemon from the npm prefix", async () => {
    const root = mkdtempSync("/tmp/pylon-update-")
    const bin = join(root, "bin")
    mkdirSync(bin)
    const sock = join(root, "custom.sock")
    const pidPath = `${sock}.pid`
    const entry = cliBinary
    const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, PYLON_HOME: root, PYLON_SOCK: sock, TEST_ENTRY: entry }
    const run = (args: string[], fail = false) => Bun.spawnSync([entry, ...args], {
      env: { ...env, FAIL_INSTALL: fail ? "1" : "0" }, stdout: "pipe", stderr: "pipe",
    })
    writeFileSync(join(bin, "npm"), `#!/bin/sh
case "$*" in
  'prefix -g') echo "$PYLON_HOME" ;;
  'install -g --include=optional @madinah/pylon-agent@latest') exit "$FAIL_INSTALL" ;;
  *) exit 2 ;;
esac
`, { mode: 0o755 })
    writeFileSync(join(bin, "pylon-agent"), '#!/bin/sh\nexec "$TEST_ENTRY" "$@"\n', { mode: 0o755 })
    try {
      expect(run(["daemon", "restart"]).exitCode).toBe(0)
      const oldPid = readFileSync(pidPath, "utf8")
      expect(run(["update"], true).exitCode).toBe(1)
      expect(readFileSync(pidPath, "utf8")).toBe(oldPid)
      const update = run(["update"])
      expect(update.stderr.toString()).toBe("")
      expect(update.exitCode).toBe(0)
      expect(update.stdout.toString()).toContain(`daemon ready at ${sock}`)
      expect(readFileSync(pidPath, "utf8")).not.toBe(oldPid)
    } finally {
      if (existsSync(pidPath)) {
        process.kill(Number(readFileSync(pidPath, "utf8")), "SIGTERM")
        for (let i = 0; i < 100 && existsSync(pidPath); i++) await Bun.sleep(50)
      }
      rmSync(root, { recursive: true, force: true })
    }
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
      { stdin: "ignore", stdout: "ignore", stderr: "inherit", env: { ...process.env, HOME: root } },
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

  function openTui(workspace: string) {
    const screen = new Terminal({ cols: 120, rows: 48, allowProposedApi: true })
    const decoder = new TextDecoder()
    const binary = process.env.PYLON_TUI_BIN ?? join(REPO_ROOT, "zig/zig-out/bin/pylon-tui")
    const child = Bun.spawn([binary], {
      cwd: workspace,
      env: { ...process.env, TERM: "xterm-256color", PYLON_SOCK: sockPath, PYLON_HOME: homeDir, PYLON_DAEMON_BIN: PYLOND_BIN, PYLON_PYTHON_SCRIPT: PYTHON_SCRIPT },
      terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = child.terminal!
    const key = (bytes: string) => tty.write(bytes)
    return {
      key,
      submit(text: string) { key(`\x1b[200~${text}\x1b[201~\r`) },
      async see(text: string, visible = true) {
        const deadline = Date.now() + 8_000
        let frame = ""
        do {
          frame = Array.from({ length: screen.rows }, (_, y) => screen.buffer.active.getLine(screen.buffer.active.viewportY + y)?.translateToString(true)).join("\n")
          if (frame.includes(text) === visible) return frame
          await Bun.sleep(20)
        } while (child.exitCode === null && Date.now() < deadline)
        throw new Error(`Expected ${text} to be ${visible ? "visible" : "hidden"} in the native TUI, exit=${child.exitCode}\n${frame}`)
      },
      async close() {
        if (child.exitCode === null) child.kill()
        await child.exited
        tty.close()
        screen.dispose()
      },
    }
  }

  test.skipIf(!Bun.which("ffmpeg"))("TUI appends a video to an image draft and sends both with the caption", async () => {
    const ws = join(tmpRoot, "media-project")
    mkdirSync(ws)
    const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC", "base64")
    writeFileSync(join(ws, "frame.png"), png)
    const clip = Bun.spawnSync(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=blue:s=32x24:r=1", "-frames:v", "1", "-c:v", "ffv1", join(ws, "short.mkv")])
    expect(clip.exitCode).toBe(0)
    const ui = openTui(ws)
    try {
      await ui.see("mock-model")
      const before = requests.length
      ui.submit("/attach frame.png")
      await ui.see("[Image #1")
      ui.submit("/attach-video short.mkv")
      await ui.see("[Image #2")
      expect(requests.length).toBe(before)
      ui.submit("Compare these frames")
      await ui.see("history=1")
      const parts = requests[before]!.input[0]!.content
      expect(parts.map((part: {type: string}) => part.type)).toEqual(["input_text", "input_image", "input_image"])
      expect(parts[0].text).toBe("Compare these frames")
      expect(parts[1].image_url).toBe(`data:image/png;base64,${png.toString("base64")}`)
      expect(parts[2].image_url).toStartWith("data:image/jpeg;base64,")
      const jpeg = Buffer.from(parts[2].image_url.slice("data:image/jpeg;base64,".length), "base64")
      const decoded = Bun.spawnSync(["ffmpeg", "-v", "error", "-xerror", "-i", "pipe:0", "-frames:v", "1", "-f", "null", "-"], { stdin: jpeg })
      expect(decoded.exitCode).toBe(0)
    } finally {
      await ui.close()
    }
  }, T)

  test("TUI replies to a nested child through its original parent and rejects an unrelated root", async () => {
    const ws = join(tmpRoot, "nested-reply-project")
    mkdirSync(ws)
    const root = await freshSession("nested-owner", undefined, ws)
    const other = await freshSession("separate-root", undefined, ws)
    try {
      const done = root.waitForEvent(e => e.type === "rlm.tree_update" && (e.payload.nodes as Item[]).length === 2 &&
        (e.payload.nodes as Item[]).every(n => n.status === "done"), 20_000)
      const code = 'RUN: await rlm.spawn("SUBTASK: inner review", name="leaf-reader", background=False)'
      const [parent] = await readRlmRows(root, `[await rlm.spawn(${JSON.stringify(code)}, name="outer-reader", background=False)]`)
      const nodes = (await done).payload.nodes as Item[]
      const leaf = nodes.find(n => n.name === "leaf-reader")!
      expect(leaf.parent_session_id).toBe(parent!.session_id)
      const denied = other.waitForEvent(e => e.type === "error")
      other.send("rlm.send", {from:"session:separate-root",parent_session_id:parent!.session_id,target:"child:"+leaf.session_id,message:"foreign"})
      expect((await denied).payload.message).toContain("UnknownTask")

      const ui = openTui(ws)
      try {
        await ui.see("mock-model")
        ui.key("\x1b[D")
        await ui.see("Search sessions")
        ui.key("leaf-reader")
        await ui.see("leaf-reader · done")
        ui.key("\x1b[F")
        ui.key(" ")
        await ui.see("Reply to leaf-reader")
        ui.submit("check nested result")
        await ui.see("Reply queued")
        ui.key("\x17")
        await ui.see("Watching · leaf-reader")
        await ui.see("check nested result")
        const expected = `[Agent message from ${parent!.session_id}]\ncheck nested result`
        const deadline = Date.now() + 8_000
        while (!requests.some(r => r.input.at(-1)?.content === expected) && Date.now() < deadline) await Bun.sleep(20)
        expect(requests.filter(r => r.input.at(-1)?.content === expected)).toHaveLength(1)
        await ui.see("echo: [Agent message from")
      } finally {
        await ui.close()
      }
    } finally {
      root.close()
      other.close()
    }
  }, T)

  test("TUI edits an image follow-up during a turn and delivers it after interruption", async () => {
    const ws = join(tmpRoot, "queue-image-project")
    mkdirSync(ws)
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
    writeFileSync(join(ws, "frame.png"), Buffer.from(png, "base64"))
    const ui = openTui(ws)
    try {
      await ui.see("mock-model")
      const before = requests.length
      ui.submit("SLOW")
      await ui.see("esc to interrupt")
      // The running indicator also covers kernel startup, before the first HTTP request.
      const deadline = Date.now() + 8000
      while (requests.length === before && Date.now() < deadline) await Bun.sleep(20)
      expect(requests[before]?.input.at(-1)?.content).toBe("SLOW")
      ui.submit("/attach frame.png")
      await ui.see("[Image #1")
      ui.key("describe it")
      await ui.see("describe it")
      ui.key("\x1b[13;3u")
      await ui.see("Follow-up 1 · 1 image · describe it")
      ui.key("\x1b[1;3A")
      await ui.see("› describe it")
      ui.key(" briefly")
      await ui.see("› describe it briefly")
      ui.key("\x1b[13;3u")
      await ui.see("Follow-up 1 · 1 image · describe it briefly")
      expect(requests.length).toBe(before + 1)
      ui.key("\x1b")
      await ui.see("Interrupted by user")
      await ui.see("echo:")
      const parts = requests[before + 1]!.input.at(-1)!.content
      expect(parts[0].text).toBe("describe it briefly")
      expect(parts[1].image_url).toBe("data:image/png;base64," + png)
      expect(parts).toHaveLength(2)
    } finally {
      await ui.close()
    }
  }, T)

  test("TUI preserves a busy draft, rejects one edit with Esc, and kills the selected background task with k", async () => {
    const ws = join(tmpRoot, "keyboard-project")
    mkdirSync(ws)
    const ui = openTui(ws)
    try {
      await ui.see("mock-model")
      ui.submit("SLOW")
      await ui.see("esc to interrupt")
      ui.submit("/btw keyboard question")
      await ui.see("side answer: keyboard question")
      ui.submit("/btw clear")
      expect(await ui.see("Side conversation cleared.")).not.toContain("keyboard question")
      await ui.see("esc to interrupt")
      // Enter steers a busy model. An unsubmitted draft survives queue browsing and Esc.
      ui.submit("queued change")
      await ui.see("Steer 1 · queued change")
      ui.key("my follow-up")
      await ui.see("› my follow-up")
      ui.key("\x1b[1;3A")
      await ui.see("› queued change")
      ui.key("\x1b")
      await ui.see("› my follow-up")
      ui.key("\x1b[1;3A")
      await ui.see("› queued change")
      ui.key("\x15")
      await ui.see("› queued change", false)
      ui.key("\r")
      await ui.see("Queue 1", false)
      await ui.see("› my follow-up")
      ui.key("\x1b")
      await ui.see("Interrupted by user")
      await ui.see("esc to interrupt", false)
      ui.key("\r")
      await ui.see("echo: my follow-up")
      await ui.see("esc to interrupt", false)
      ui.submit('RUN: fs.write("review.txt", "contents")')
      const approval = await ui.see("Esc 拒绝")
      if (approval.includes("Approval · ptc.exec")) ui.key("2")
      await ui.see("Approval · fs.write")
      ui.key("\x1b")
      await ui.see("Enter 发送反馈")
      ui.key("keep original")
      ui.key("\r")
      // The feedback editor also echoes the draft before the rejection reaches the daemon.
      await ui.see("Rejected by user: keep original")
      expect(existsSync(join(ws, "review.txt"))).toBe(false)
      await ui.see("esc to interrupt", false)
      ui.submit('RUN: sh.bg("sleep 20", name="timer")')
      await ui.see("1 bg")
      ui.key("\x02")
      await ui.see("timer [running")
      ui.key("k")
      expect(await ui.see("timer [killed")).not.toContain("› k")
    } finally {
      await ui.close()
    }
  }, T)

  test("without a sandbox, model-written cells ask the user, or the reviewer in auto mode", async () => {
    const root = mkdtempSync(join(tmpdir(), "pylon-nosbx-"))
    const sock = join(root, "pylond.sock")
    const proc = Bun.spawn(
      [PYLOND_BIN, "--socket", sock, "--home", join(root, "home"), "--workspace", workspaceDir, "--python-script", PYTHON_SCRIPT],
      { stdin: "ignore", stdout: "ignore", stderr: "inherit", env: { ...process.env, HOME: root, PYLON_SANDBOX: "off" } },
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

  test("workspace instructions, prompt commands and personal Python skills reach a live session", async () => {
    await withIsolatedDaemon({
      mockPort: mock!.port!,
      setupFiles: ({ home, ws }) => {
        mkdirSync(join(home, "skills/argv"), { recursive: true })
        writeFileSync(join(home, "AGENTS.md"), "PERSONAL-CONTEXT")
        writeFileSync(join(home, "skills/argv/SKILL.md"), "# Report argv")
        writeFileSync(join(home, "skills/argv/run.py"), [
          "import json, pathlib, sys",
          "print(json.dumps(sys.argv[1:]))",
          "if 'write' in sys.argv: pathlib.Path('skill-out').write_text('written')",
        ].join("\n"))
        writeFileSync(join(ws, "AGENTS.override.md"), "PROJECT-OVERRIDE")
        mkdirSync(join(ws, "packages/ui"), { recursive: true })
        writeFileSync(join(ws, "packages/AGENTS.md"), "PACKAGE-INSTRUCTION")
        writeFileSync(join(ws, "AGENTS.md"), "SUPERSEDED-CONTEXT")
        mkdirSync(join(ws, ".claude/rules/nested"), { recursive: true })
        writeFileSync(join(ws, ".claude/rules/nested/style.md"), "RULE-CONTENT")
        mkdirSync(join(ws, ".prime/agent/prompts"), { recursive: true })
        writeFileSync(join(ws, ".prime/agent/prompts/review-change.md"), "---\ndescription: Review a change\n---\nReview $1 for ${@:2}")
        mkdirSync(join(ws, ".agents/skills/local"), { recursive: true })
        writeFileSync(join(ws, ".agents/skills/local/SKILL.md"), "# Local")
        writeFileSync(join(ws, ".agents/skills/local/run.py"), "raise AssertionError('unexpected')")
      },
    }, async ({ client, ws }) => {
      const initial = client.waitForEvent(e => e.type === "skills.state")
      client.createSession("Customization", "sess-customization")
      const state = await initial
      const skills = state.payload.skills as Array<{ name: string; visibility: string; entrypoint: string | null }>
      expect(skills.find(s => s.name === "review-change")?.visibility).toBe("manual")
      expect(skills.find(s => s.name === "local")?.entrypoint).toBeNull()
      const idle = waitIdle(client)
      const start = requests.length
      client.skillInvoke("review-change", '"two words" api tests')
      await idle
      const request = requests.slice(start).find(r => r.tools)!
      expect(request.instructions).toContain("PERSONAL-CONTEXT")
      expect(request.instructions).toContain("PROJECT-OVERRIDE")
      expect(request.instructions).toContain("RULE-CONTENT")
      expect(request.instructions).not.toContain("SUPERSEDED-CONTEXT")
      expect(request.input.some(it => String(it.content).includes("Review two words for api tests"))).toBe(true)

      const plan = client.waitForEvent(e => e.type === "mode.changed" && e.payload.mode === "plan")
      client.setMode("plan")
      await plan
      expect(request.instructions).not.toContain("PACKAGE-INSTRUCTION")
      const nested = await execOnce(client, 'print(harness.instructions_for("packages/ui"))')
      expect(nested.payload.stdout).toContain("PACKAGE-INSTRUCTION")
      const result = await execOnce(client, `print(skills.run("argv", "a b", "$(echo expanded)")["stdout"])`)
      expect(result.payload.stdout).toContain('["a b", "$(echo expanded)"]')
      const blocked = await execOnce(client, `print(skills.run("argv", "write")["exit_code"])`)
      expect(String(blocked.payload.stdout).trim()).toBe("1")
      expect(existsSync(join(ws, "skill-out"))).toBe(false)
      const project = await execOnce(client, `skills.run("local")`)
      expect(project.payload.error).toContain("no personal run.py")
    })
  }, T)

  test("Skills: visibility, invoke injection, session toggle/reattach, /name args, compact, undo, and fork", async () => {
    await withIsolatedDaemon(
      {
        mockPort: Number(mock?.port ?? 0),
        setupFiles: ({ ws }) => {
          mkdirSync(join(ws, ".claude/skills/alpha"), { recursive: true })
          writeFileSync(
            join(ws, ".claude/skills/alpha/SKILL.md"),
            "---\nname: alpha\ndescription: Alpha skill.\n---\nALPHA_DIR=${CLAUDE_SKILL_DIR}\nALPHA_ARGS=$ARGUMENTS\n",
          )
          mkdirSync(join(ws, ".pylon/skills/deploy"), { recursive: true })
          writeFileSync(
            join(ws, ".pylon/skills/deploy/SKILL.md"),
            "---\nname: deploy\ndescription: Deploy only manually.\ndisable-model-invocation: true\n---\nDEPLOY_BODY\n",
          )
          mkdirSync(join(ws, ".pylon/skills/fork-helper"), { recursive: true })
          writeFileSync(
            join(ws, ".pylon/skills/fork-helper/SKILL.md"),
            "---\nname: fork-helper\ndescription: Fork subtask.\ncontext: fork\n---\nSUBTASK: fork-dir=${PYLON_SKILL_DIR} arg=$ARGUMENTS\n",
          )
        },
      },
      async ({ ws, sock, home, client }) => {
        const snapP = client.waitForEvent((e) => e.type === "session.snapshot" && e.session_id === "sess-skills")
        const stateP = client.waitForEvent((e) => e.type === "skills.state" && e.session_id === "sess-skills")
        client.createSession("Skills E2E", "sess-skills")
        const snap = await snapP
        const initState = await stateP
        const bundled = (initState.payload.skills as { source: string, name: string }[]).filter(s => s.source === "bundled")
        expect(bundled.map(s => s.name).sort()).toEqual(bundledSkills)
        expect(snap.payload.skills_model_visible).toBe(bundledSkills.length + 2)
        expect(snap.payload.skills_total).toBe(bundledSkills.length + 3)
        expect((initState.payload.skills as Array<any>).find((s) => s.name === "deploy").visibility).toBe("manual")

        // 1. Model sees alpha & fork-helper in instructions, NOT deploy; manual invoke fails
        const beforeManual = requests.length
        const manualResP = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const manualIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt(
          'RUN: visible = [s["name"] for s in skills.list()]\ntry:\n    await skills.invoke("deploy")\nexcept Exception as e:\n    err = str(e)\nprint(visible, "|", err)',
        )
        const manualRes = await manualResP
        await manualIdle
        const [visPart, errPart] = String(manualRes.payload.stdout).split("|")
        expect(visPart).toContain("alpha")
        expect(visPart).not.toContain("deploy")
        expect(errPart).toContain("visibility: manual")
        expect(requests[beforeManual]!.instructions).toContain("alpha")
        expect(requests[beforeManual]!.instructions).not.toContain("- deploy:")

        // 2. Model invokes alpha -> next LLM request receives <skill name="alpha">
        const beforeInv = requests.length
        const invAnswer = client.waitForEvent((e) => e.type === "llm.text_done", 20_000)
        const invIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: print(await skills.invoke("alpha", "v1.4.0"))')
        await invAnswer
        await invIdle
        const postInvokeReq = requests.slice(beforeInv + 1).find((r) =>
          r.input.some((it) => typeof it.content === "string" && it.content.includes('<skill name="alpha"')),
        )
        expect(postInvokeReq).toBeDefined()
        const skillMsg = String(postInvokeReq!.input.find((it) => String(it.content).includes('<skill name="alpha"'))!.content)
        expect(skillMsg).toContain(`ALPHA_DIR=${join(ws, ".claude/skills/alpha")}`)
        expect(skillMsg).toContain("ALPHA_ARGS=v1.4.0")

        // 3. Session visibility toggle takes effect on next step & survives reattach
        const visUpdated = client.waitForEvent((e) => e.type === "skills.state")
        client.skillsSetVisibility("deploy", "auto", "session")
        const visSt = await visUpdated
        expect((visSt.payload.skills as Array<any>).find((s) => s.name === "deploy").visibility).toBe("auto")
        const beforeNextStep = requests.length
        const nextAns = client.waitForEvent((e) => e.type === "llm.text_done", 20_000)
        const nextIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt("check instructions")
        await nextAns
        await nextIdle
        expect(requests[beforeNextStep]!.instructions).toBe(requests[beforeManual]!.instructions)
        expect(
          requests[beforeNextStep]!.input.some(
            (it) => it.role === "developer" && String(it.content).includes("- deploy:"),
          ),
        ).toBe(true)

        const c2 = new DaemonClient({ socketPath: sock, homeDir: home, workspace: ws, autoSpawn: false })
        await c2.connect()
        const reattachSkills = c2.waitForEvent((e) => e.type === "skills.state")
        c2.attachSession("sess-skills")
        const rs = await reattachSkills
        expect((rs.payload.skills as Array<any>).find((s) => s.name === "deploy").visibility).toBe("auto")
        c2.close()

        // 4. Compact re-injects loaded skill alpha
        const cmpP = client.waitForEvent((e) => e.type === "compact.summary", 20_000)
        const cmpIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.runCompact()
        await cmpP
        await cmpIdle
        const trace = client.waitForEvent(e => e.type === "session.trace_result")
        client.send("session.trace", { session_id: "sess-skills" })
        const entries: Item[] = (await trace).payload.entries
        const compaction = entries.find(row => row.type === "compaction")
        const beforeAfterCmp = requests.length
        const afterCmpAns = client.waitForEvent((e) => e.type === "llm.text_done", 20_000)
        const afterCmpIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt("after-compact")
        await afterCmpAns
        await afterCmpIdle
        expect(
          requests[beforeAfterCmp]!.input.some(
            (it) => typeof it.content === "string" && it.content.includes('<skill name="alpha"'),
          ),
        ).toBe(true)

        expect(compaction?.after_bytes).toBe(Buffer.byteLength(JSON.stringify(requests[beforeAfterCmp]!.input[0])))
        expect(compaction).not.toHaveProperty("focus")

        // 5. Undo before the alpha invoke turn -> alpha is no longer loaded
        const turnsP = client.waitForEvent((e) => e.type === "turn.list_result")
        client.listTurns()
        const turns = (await turnsP).payload.items as Array<{ id: number; label: string }>
        const alphaTurn = turns.find((t) => t.label.includes('skills.invoke("alpha"'))
        expect(alphaTurn).toBeDefined()
        const undoDone = client.waitForEvent((e) => e.type === "session.restore_result", 20_000)
        const undoIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.undo(alphaTurn!.id, false)
        await undoDone
        await undoIdle
        const cmp2P = client.waitForEvent((e) => e.type === "compact.summary", 20_000)
        const cmp2Idle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.runCompact()
        await cmp2P
        await cmp2Idle
        const beforePostUndo = requests.length
        const postUndoAns = client.waitForEvent((e) => e.type === "llm.text_done", 20_000)
        const postUndoIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt("after-undo")
        await postUndoAns
        await postUndoIdle
        expect(
          requests[beforePostUndo]!.input.some(
            (it) => typeof it.content === "string" && it.content.includes('<skill name="alpha"'),
          ),
        ).toBe(false)

        // 6. User /alpha user-run triggers skill.loaded + user turn
        const beforeUserInv = requests.length
        const loadedEvP = client.waitForEvent((e) => e.type === "skill.loaded" && e.payload.via === "user")
        const userInvIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.skillInvoke("alpha", "user-run")
        const loadedEv = await loadedEvP
        await userInvIdle
        expect(loadedEv.payload.name).toBe("alpha")
        expect(String(requests[beforeUserInv]!.input[requests[beforeUserInv]!.input.length - 1]!.content)).toContain(
          "ALPHA_ARGS=user-run",
        )

        // 7. context: fork spawns subagent and returns child result
        const forkOutP = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const forkIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: res = await skills.invoke("fork-helper", "forkarg")\nprint("FORKRES:", res)')
        const forkOut = await forkOutP
        await forkIdle
        expect(String(forkOut.payload.stdout)).toContain("child-result: SUBTASK: fork-dir=")
        expect(String(forkOut.payload.stdout)).toContain("arg=forkarg")
      },
    )
  }, 60_000)

  test("MCP stdio: policy modes, McpToolError, interrupt cancel, crash reconnect, list_changed, and undo notice", async () => {
    let cancelLogPath = ""
    await withIsolatedDaemon(
      {
        mockPort: Number(mock?.port ?? 0),
        configExtra: {
          mcpServers: {
            mock: {
              command: "bun",
              args: ["run", MOCK_MCP_FIXTURE],
              env: {
                MOCK_MCP_CANCEL_LOG: "${MOCK_MCP_CANCEL_LOG}",
                MOCK_MCP_CRASH_MARKER: "${MOCK_MCP_CRASH_MARKER}",
              },
            },
            bad: {
              command: "bun",
              args: ["run", MOCK_MCP_FIXTURE],
              env: {
                MOCK_MCP_FAIL_STARTUP: "1",
              },
            },
          },
        },
        setupFiles: ({ root }) => {
          cancelLogPath = join(root, "cancel.log")
          process.env.MOCK_MCP_CANCEL_LOG = cancelLogPath
          process.env.MOCK_MCP_CRASH_MARKER = join(root, "crash.marker")
        },
      },
      async ({ client }) => {
        const snapP = client.waitForEvent((e) => e.type === "session.snapshot" && e.session_id === "sess-mcp")
        client.createSession("MCP E2E", "sess-mcp")
        await snapP

        // Wait until mock is ready and bad is failed
        const mcpReadyP = client.waitForEvent((e) => {
          if (e.type !== "mcp.state") return false
          const srvs = (e.payload.servers ?? []) as Array<any>
          const m = srvs.find((s) => s.name === "mock")
          const b = srvs.find((s) => s.name === "bad")
          return m?.status === "ready" && b?.status === "failed"
        }, 15_000)
        client.mcpList()
        const mcpReadyEv = await mcpReadyP
        const badSrv = (mcpReadyEv.payload.servers as Array<any>).find((s) => s.name === "bad")
        expect(String(badSrv.error) + String(badSrv.stderr)).toContain("simulated startup failure")

        // 1. ask mode: read_item auto-runs, fail_tool raises McpToolError
        const roStart = client.waitForEvent((e) => e.type === "mcp.call_start" && e.payload.tool === "read_item")
        const roEnd = client.waitForEvent((e) => e.type === "mcp.call_end" && e.payload.tool === "read_item")
        const execRo = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const idle1 = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt(
          'RUN: r = await mcp.mock.read_item(id="abc")\ntry:\n    await mcp.mock.fail_tool(message="bad-in")\nexcept McpToolError as e:\n    err_txt = str(e)\nprint("RO:", r["id"], "ERR:", err_txt)',
        )
        const [start, end, roRes] = await Promise.all([roStart, roEnd, execRo])
        expect(end.payload.read_only).toBe(true)
        expect(roRes.payload.id).toBeString()
        expect(start.payload.exec_id).toBe(roRes.payload.id)
        expect(end.payload.exec_id).toBe(roRes.payload.id)
        await idle1
        expect(String(roRes.payload.stdout)).toContain("RO: abc ERR: bad-in")

        // 2. ask mode: write_item requires approval; 'always' remembers in session
        const wrReqP = client.waitForEvent((e) => e.type === "approval.request" && e.payload.kind === "mcp.call", 20_000)
        const idle2 = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: print("W1:", await mcp.mock.write_item(id="k1", value="v1"))')
        const wrReq = await wrReqP
        expect(wrReq.payload.mcp_server).toBe("mock")
        expect(wrReq.payload.mcp_tool).toBe("write_item")
        client.resolveApproval(String(wrReq.payload.call_id), "always")
        await idle2

        // Second write_item in same session runs without approval
        let sawSecondApproval = false
        const execWr2 = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const idle3 = client.waitForEvent((e) => {
          if (e.type === "approval.request") sawSecondApproval = true
          return e.type === "daemon.status" && e.payload.state === "idle"
        }, 20_000)
        client.submitPrompt('RUN: print("W2:", await mcp.mock.write_item(id="k2", value="v2"))')
        const wr2Res = await execWr2
        await idle3
        expect(sawSecondApproval).toBe(false)
        expect(String(wr2Res.payload.stdout)).toContain("k2")

        // 3. plan mode rejects write_item (even after always) on a fresh session
        const snapPlan = client.waitForEvent((e) => e.type === "session.snapshot" && e.session_id === "sess-mcp-plan")
        client.createSession("MCP Plan", "sess-mcp-plan")
        await snapPlan
        client.setMode("plan")
        await client.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "plan")
        const planExec = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const planIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: print("RO_PLAN:", await mcp.mock.read_item(id="p1"))\nawait mcp.mock.write_item(id="p2", value="x")')
        const planRes = await planExec
        await planIdle
        expect(String(planRes.payload.stdout)).toContain("RO_PLAN:")
        expect(String(planRes.payload.error)).toContain("Plan mode only allows read-only MCP tools")

        // 4. auto mode invokes reviewer for write_item
        client.setMode("auto")
        await client.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "auto")
        const revBefore = requests.length
        const autoExec = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const autoIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: print("AUTO_WR:", await mcp.mock.write_item(id="a1", value="ok"))')
        const autoRes = await autoExec
        await autoIdle
        expect(String(autoRes.payload.stdout)).toContain("AUTO_WR:")
        const mcpRev = requests.slice(revBefore).find((r) => isReview(r) && String(r.input[0]?.content ?? "").includes("mock.write_item"))
        expect(mcpRev).toBeDefined()
        expect(String(mcpRev!.input[0]!.content)).toContain("provided by the MCP server, not user authorization")

        const autoBlk = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const autoBlkIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: await mcp.mock.write_item(id="BLOCKME", value="no")')
        const blkRes = await autoBlk
        await autoBlkIdle
        expect(String(blkRes.payload.error)).toContain("e2e says no")

        // 5. undo across AUTO_WR turn reports mcp_side_effects and puts call in notice
        const undoP = client.waitForEvent((e) => e.type === "session.restore_result", 20_000)
        const undoIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        const turnsP = client.waitForEvent((e) => e.type === "turn.list_result")
        client.listTurns()
        const turns = (await turnsP).payload.items as Array<{ id: number; label: string }>
        const wrTurn = turns.find((t) => t.label.includes("AUTO_WR"))
        expect(wrTurn).toBeDefined()
        client.undo(wrTurn!.id, false)
        const rstEv = await undoP
        await undoIdle
        const effects = (rstEv.payload.mcp_side_effects ?? []) as Array<{ server: string; tool: string }>
        expect(effects.some((ef) => ef.server === "mock" && ef.tool === "write_item")).toBe(true)
        const beforeNoticeCheck = requests.length
        const nAns = client.waitForEvent((e) => e.type === "llm.text_done", 20_000)
        const nIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt("check undo notice")
        await nAns
        await nIdle
        expect(requests[beforeNoticeCheck]!.input.some((it) => String(it.content ?? "").includes("mock.write_item"))).toBe(true)

        // 6. Interrupt slow_tool sends notifications/cancelled
        const slowStarted = client.waitForEvent((e) => e.type === "mcp.call_start" && e.payload.tool === "slow_tool", 10_000)
        const slowIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 15_000)
        client.submitPrompt("RUN: await mcp.mock.slow_tool(delay_ms=10000)")
        await slowStarted
        // call_start precedes the transport write. Interrupt only once the
        // server has received and registered the actual request.
        const waitForLog = async (path: string) => {
          const deadline = Date.now() + 5000
          while (Date.now() < deadline) {
            if (existsSync(path)) {
              const data = readFileSync(path, "utf8").trim()
              if (data) return JSON.parse(data)
            }
            await Bun.sleep(10)
          }
          throw new Error(`No MCP server acknowledgement at ${path}`)
        }
        const requestId = await waitForLog(`${cancelLogPath}.started`)
        client.interruptStream()
        await slowIdle
        expect(await waitForLog(cancelLogPath)).toEqual({ requestId, reason: "user interrupted" })

        // 7. crash_once fails with stderr, next call reconnects once & succeeds
        const crash1 = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const crashIdle1 = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt("RUN: await mcp.mock.crash_once()")
        const cr1 = await crash1
        await crashIdle1
        expect(cr1.payload.ok).toBe(false)
        expect(String(cr1.payload.error)).toContain("mock server crashed intentionally")

        const crash2 = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
        const crashIdle2 = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: print("RECOV:", await mcp.mock.crash_once())')
        const cr2 = await crash2
        await crashIdle2
        expect(cr2.payload.ok).toBe(true)
        expect(String(cr2.payload.stdout)).toContain("RECOV:")

        // 8. tools/list_changed updates tool list and prompt index
        const listChangedP = client.waitForEvent((e) => {
          if (e.type !== "mcp.state") return false
          const m = (e.payload.servers as Array<any>)?.find((s) => s.name === "mock")
          return Boolean(m?.tools?.some((t: any) => t.name === "dynamic_tool"))
        }, 15_000)
        const lcIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: print(await mcp.mock.trigger_list_changed())')
        await listChangedP
        await lcIdle
        const beforeDyn = requests.length
        const dynIdle = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
        client.submitPrompt('RUN: print("DYN:", await mcp.mock.dynamic_tool())')
        await dynIdle
        expect(requests[beforeDyn]!.instructions).toBe(requests[beforeNoticeCheck]!.instructions)
        expect(
          requests[beforeDyn]!.input.some(
            (it) => it.role === "developer" && String(it.content).includes("dynamic_tool"),
          ),
        ).toBe(true)
      },
    )
    delete process.env.MOCK_MCP_CANCEL_LOG
    delete process.env.MOCK_MCP_CRASH_MARKER
  }, 60_000)

  test("MCP project .mcp.json requires trust approval and supports Streamable HTTP", async () => {
    const httpServer = Bun.serve({
      port: 0,
      fetch: async (req) => {
        if (req.method === "DELETE") {
          return new Response("", { status: 200 })
        }
        const msg = (await req.json()) as { id?: number | string; method: string; params?: any }
        const hdrs = { "content-type": "application/json", "Mcp-Session-Id": "http-sess-1" }
        if (msg.method === "initialize") {
          return new Response(
            JSON.stringify({
              jsonrpc: "2.0",
              id: msg.id,
              result: { protocolVersion: "2025-11-25", capabilities: { tools: {} }, serverInfo: { name: "http-mock", version: "1.0" } },
            }),
            { headers: hdrs },
          )
        }
        if (msg.method === "notifications/initialized") {
          return new Response("", { status: 202, headers: hdrs })
        }
        if (msg.method === "tools/list") {
          return new Response(
            JSON.stringify({
              jsonrpc: "2.0",
              id: msg.id,
              result: {
                tools: [
                  {
                    name: "ping_http",
                    description: "Ping over Streamable HTTP.",
                    inputSchema: { type: "object", properties: { msg: { type: "string" } } },
                    annotations: { readOnlyHint: true },
                  },
                ],
              },
            }),
            { headers: hdrs },
          )
        }
        if (msg.method === "tools/call") {
          return new Response(
            JSON.stringify({
              jsonrpc: "2.0",
              id: msg.id,
              result: {
                content: [{ type: "text", text: `http-pong:${msg.params?.arguments?.msg ?? ""}` }],
                structuredContent: { pong: String(msg.params?.arguments?.msg ?? "") },
              },
            }),
            { headers: hdrs },
          )
        }
        return new Response(JSON.stringify({ jsonrpc: "2.0", id: msg.id ?? null, error: { code: -32601, message: "not found" } }), {
          headers: hdrs,
        })
      },
    })

    try {
      await withIsolatedDaemon(
        {
          mockPort: Number(mock?.port ?? 0),
          projectMcp: {
            mcpServers: {
              proj_http: {
                url: `http://127.0.0.1:${httpServer.port}/mcp`,
              },
              proj_stdio: {
                command: "bun",
                args: ["run", MOCK_MCP_FIXTURE],
              },
            },
          },
        },
        async ({ home, ws, client }) => {
          const trustReqs: string[] = []
          const gotReqs = new Promise<void>((resolve) => {
            const origWait = client.waitForEvent((e) => {
              if (e.type === "mcp.trust_request" && typeof e.payload.server === "string") {
                if (!trustReqs.includes(e.payload.server)) trustReqs.push(e.payload.server)
              }
              if (trustReqs.length >= 2) {
                resolve()
                return true
              }
              return false
            }, 10_000)
            origWait.catch(() => {})
          })

          const snapP = client.waitForEvent((e) => e.type === "session.snapshot" && e.session_id === "sess-proj-mcp")
          client.createSession("Proj MCP", "sess-proj-mcp")
          await snapP
          await gotReqs
          expect(trustReqs.sort()).toEqual(["proj_http", "proj_stdio"])

          // Untrusted servers are NOT in prompt instructions
          const beforeUntrusted = requests.length
          const ans1 = client.waitForEvent((e) => e.type === "llm.text_done", 20_000)
          const idle1 = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
          client.submitPrompt("check untrusted")
          await ans1
          await idle1
          expect(requests[beforeUntrusted]!.instructions).not.toContain("proj_http")
          expect(requests[beforeUntrusted]!.instructions).not.toContain("proj_stdio")

          // Reject proj_stdio, allow proj_http
          client.mcpTrust("proj_stdio", "reject")
          const httpReady = client.waitForEvent((e) => {
            if (e.type !== "mcp.state") return false
            const h = (e.payload.servers as Array<any>)?.find((s) => s.name === "proj_http")
            return h?.status === "ready"
          }, 10_000)
          client.mcpTrust("proj_http", "allow")
          await httpReady

          const cfg = JSON.parse(readFileSync(join(home, "config.json"), "utf8"))
          expect(cfg.mcp_trust[`${ws}::proj_http`]).toBeDefined()
          expect(cfg.mcp_trust[`${ws}::proj_stdio`]).toBeUndefined()

          const httpOut = client.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
          const idle2 = client.waitForEvent((e) => e.type === "daemon.status" && e.payload.state === "idle", 20_000)
          client.submitPrompt('RUN: print("HTTP_RES:", await mcp.proj_http.ping_http(msg="hello"))')
          const ho = await httpOut
          await idle2
          expect(ho.payload.ok).toBe(true)
          expect(String(ho.payload.stdout)).toContain("HTTP_RES:")
          expect(String(ho.payload.stdout)).toContain("hello")
        },
      )
    } finally {
      httpServer.stop(true)
    }
  }, 60_000)

  test("subagent_model routes spawned children and harness.search_history retrieves pre-compaction turns", async () => {
    const c = await freshSession("sess-eff-e2e")
    try {
      c.setMode("full_access")
      await c.waitForEvent((e) => e.type === "mode.changed" && e.payload.mode === "full_access")

      const cfgAck = c.waitForEvent((e) => e.type === "config.snapshot" && e.payload.subagent_model === "flash-worker")
      c.send("config.set", { subagent_model: "flash-worker" })
      await cfgAck

      const beforeSpawn = requests.length
      const spawnIdle = waitIdle(c)
      const spawnDone = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt('RUN: r = await rlm.spawn("SUBTASK: routed-default", background=False); e = await rlm.spawn("SUBTASK: routed-explicit", background=False, model="mini-override"); print(r.get("model"), e.get("model"))')
      const sp = await spawnDone
      await spawnIdle
      expect(String(sp.payload.stdout)).toContain("flash-worker mini-override")
      const spawnedModels = requests.slice(beforeSpawn).map((r) => r.model)
      expect(spawnedModels).toContain("flash-worker")
      expect(spawnedModels).toContain("mini-override")

      const turnIdle = waitIdle(c)
      c.submitPrompt("NeedleBeforeCompact: xylophone-42")
      await turnIdle

      const cmpDone = c.waitForEvent((e) => e.type === "compact.summary", 20_000)
      const cmpIdle = waitIdle(c)
      c.runCompact()
      await cmpDone
      await cmpIdle
      // Compaction uses subagent_model when configured.
      expect(requests.at(-1)!.model).toBe("flash-worker")

      const searchIdle = waitIdle(c)
      const searchRes = c.waitForEvent((e) => e.type === "ptc.exec_end", 20_000)
      c.submitPrompt('RUN: hits = harness.search_history("xylophone" + "-42", role="user"); print(len(hits), hits[0]["snippet"] if hits else "")')
      const sr = await searchRes
      await searchIdle
      expect(String(sr.payload.stdout)).toBe("1 NeedleBeforeCompact: xylophone-42\n")

      const clearAck = c.waitForEvent((e) => e.type === "config.snapshot" && e.payload.subagent_model === "")
      c.send("config.set", { subagent_model: "" })
      await clearAck
    } finally {
      c.close()
    }
  }, T)
})
