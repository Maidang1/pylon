import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type Call = { instructions: string; input: { content?: string }[]; tools?: unknown[] }
type Model = {
  edits: object[]
  hold?: Promise<void>
  emptySummary?: boolean
  fail?: boolean
  overflowOnce?: boolean
  tokens?: number
  compacting?: boolean
  holdCompact?: Promise<void>
}
type Revision = { id: string; target: string; automatic?: boolean; restored: boolean }
const memory = { action: "create", kind: "memory", id: "fixture", title: "Local registry", content: "USE-LOOPBACK-ONLY", reason: "Repeated test constraint" }

async function until(done: () => boolean, label: string) {
  for (let i = 0; i < 250; i++) {
    if (done()) return
    await Bun.sleep(20)
  }
  throw Error("Timed out waiting for " + label)
}

async function automatic(f: Fixture, run: (t: {
  calls: Call[]
  model: Model
  compact: () => Promise<void>
  auto: (enabled?: boolean) => Promise<string>
  mode: (mode: string) => Promise<void>
  history: () => Promise<Revision[]>
  configure: (config: object) => void
  notices: () => string[]
}) => Promise<void>, notices = true) {
  const calls: Call[] = []
  const model: Model = { edits: [memory] }
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as Call
    let delta = "answer: " + body.input.at(-1)?.content
    if (body.tools && model.overflowOnce) {
      model.overflowOnce = false
      return Response.json({ error: { code: "context_length_exceeded", message: "context_length_exceeded" } }, { status: 400 })
    }
    if (body.instructions.includes("You compress")) {
      model.compacting = true
      await model.holdCompact
      delta = model.emptySummary ? "" : "COMPACT-EVIDENCE: use a local registry"
    }
    if (body.instructions.includes("Automatic refinement triggered by compact")) {
      calls.push(body)
      await model.hold
      if (model.fail) return new Response("busy", { status: 503 })
      delta = JSON.stringify({ summary: "Fixture convention", rationale: "Repeated", expectedOutcome: "Verify on next run", edits: model.edits })
    }
    const events = [{ type: "response.output_text.delta", delta },
      { type: "response.completed", response: { usage: { input_tokens: model.tokens ?? 4, output_tokens: 2 } } }]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  try {
    if (notices) await f.request("workspace.select", { path: f.ws, refinement_notices: true }, "workspace.selected")
    await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test", model: "mock" }, "config.snapshot")
    await f.snapshot("session.create", { session_id: "automatic" })
    await f.prompt("test the local registry twice")
    await run({
      calls, model,
      async compact() {
        await Promise.all([f.waitForIdle(), f.request("compact.run", {}, "daemon.status")])
      },
      async auto(enabled) {
        return String((await f.request("refine.auto", enabled === undefined ? {} : { enabled }, "system.notice")).payload.text)
      },
      async mode(mode) { await f.request("mode.set", { mode }, "mode.changed") },
      async history() { return (await f.request("refine.history", {}, "refine.revisions")).payload.revisions as Revision[] },
      configure(config) { writeFileSync(join(f.home, "settings.json"), JSON.stringify(config)) },
      notices() { return f.replay.filter(e => e.type === "system.notice").map(e => String(e.payload.text)) },
    })
  } finally { mock.stop(true) }
}

test("a headless client with no cost notice capability cannot trigger paid refinement", () =>
  withSessionDaemon(f => automatic(f, async ({ auto, calls, mode, compact }) => {
    await mode("full_access")
    expect(await auto(true)).toContain("notices=false")
    await compact()
    expect(await auto()).toContain("pending=false running=false")
    expect(calls).toHaveLength(0)
  }, false)), 30_000)

test("threshold and overflow compactions only start a helper after queued foreground work", () =>
  withSessionDaemon(f => automatic(f, async ({ configure, calls, model, notices }) => {
    configure({ autoRefine: { enabled: true, cooldownMs: 0 } })
    model.edits = []
    model.tokens = 125_000
    await f.prompt("measure a large input")
    model.tokens = 4
    const gate = Promise.withResolvers<void>()
    model.holdCompact = gate.promise
    const idle = f.waitForIdle()
    try {
      await f.request("prompt.submit", { text: "cross threshold" }, "turn.accepted")
      await until(() => !!model.compacting, "threshold compaction")
      const queued = await f.request("prompt.queue", { text: "finish this queued turn" }, "prompt.received")
      expect(queued.payload.delivery).toBe("queued")
      expect(calls).toHaveLength(0)
    } finally { gate.resolve() }
    await idle
    await until(() => notices().some(n => n.includes("no durable changes")), "threshold result")
    expect(calls).toHaveLength(1)
    expect(calls[0]!.input[0]!.content).toContain("answer: finish this queued turn")
    model.overflowOnce = true
    await f.prompt("overflow this time")
    await until(() => notices().filter(n => n.includes("no durable changes")).length === 2, "overflow result")
    expect(notices().some(n => n.includes("Context window exceeded"))).toBe(true)
    expect(calls).toHaveLength(2)
    expect(calls[1]!.input[0]!.content).toContain("answer: overflow this time")
  })), 30_000)

test("automatic refinement requires user consent and a successful compaction in a writable session", () =>
  withSessionDaemon(f => automatic(f, async ({ auto, calls, compact, mode, model, configure }) => {
    mkdirSync(join(f.ws, ".pylon"), { recursive: true })
    writeFileSync(join(f.ws, ".pylon/settings.json"), JSON.stringify({ autoRefine: { enabled: true } }))
    expect(await auto()).toContain("enabled=false")
    await compact()
    expect(await auto()).toContain("pending=false running=false")
    configure({ harnessRefinements: false, autoRefine: { enabled: true } })
    expect((await f.request("refine.auto", { enabled: true }, "error")).payload.message).toContain("HarnessRefinementsDisabled")
    await compact()
    expect(await auto(false)).toContain("enabled=false")
    configure({ other: 1, autoRefine: { compact: false, turnInterval: 1 } })
    expect(await auto(true)).toContain("compact=false")
    await compact()
    expect(await auto()).toContain("pending=false running=false")
    expect(JSON.parse(readFileSync(join(f.home, "settings.json"), "utf8")).other).toBe(1)
    configure({ autoRefine: { enabled: true, turnInterval: 1 } })
    await f.prompt("ordinary turns do not arm refinement")
    await mode("plan")
    await compact()
    expect(await auto()).toContain("pending=false running=false")
    await mode("ask")
    model.emptySummary = true
    await compact()
    expect(f.replay.some(e => e.type === "error" && String(e.payload.message).includes("Compaction failed"))).toBe(true)
    expect(await auto()).toContain("pending=false running=false")
    expect(calls).toHaveLength(0)
  })), 30_000)

test("full access saves only session entries, charges one tool-free request and supports rollback", () =>
  withSessionDaemon(f => automatic(f, async ({ auto, calls, compact, mode, history, notices }) => {
    await mode("full_access")
    const status = await auto(true)
    expect(status).toContain("cooldownMs=1200000")
    expect(status).toContain("cooldownRemainingMs=0 notices=true")
    await compact()
    await until(() => notices().some(n => n.includes("saved 1 local")), "local save")
    expect(calls).toHaveLength(1)
    expect(calls[0]!.tools ?? []).toEqual([])
    expect(calls[0]!.instructions).toContain("empty edits array")
    expect(calls[0]!.input[0]!.content).toContain("COMPACT-EVIDENCE")
    const start = notices().find(n => n.includes("sending one background request"))
    expect(start).toContain("may incur charges")
    expect(start).toContain("/refine auto off")
    const trace = await f.request("session.trace", { session_id: "automatic" }, "session.trace_result")
    const usage = (trace.payload.entries as { type: string; input_tokens: number }[]).filter(e => e.type === "usage")
    expect(usage.map(e => e.input_tokens)).toEqual([4, 4, 4])
    const rows = await history()
    expect(rows).toHaveLength(1)
    expect(rows[0]).toMatchObject({ automatic: true, target: "local/memory/fixture" })
    const file = join(f.home, "session-artifacts/automatic/harness/harness_state.json")
    const state = JSON.parse(readFileSync(file, "utf8"))
    expect(state.entries.memory.fixture.source).toBe("auto")
    expect(state.refinements.at(-1).trigger).toBe("compact")
    expect(existsSync(join(f.home, "harness/harness_state.json"))).toBe(false)
    expect((await f.request("prompt.inspect", {}, "prompt.instructions")).payload.text).toContain("USE-LOOPBACK-ONLY")
    await compact()
    expect(await auto()).toContain("pending=true running=false")
    expect(calls).toHaveLength(1)
    await auto(false)
    await f.request("refine.rollback", { id: rows[0]!.id }, "refine.revisions")
    expect((await history()).find(r => r.id === rows[0]!.id)?.restored).toBe(true)
    expect((await f.request("prompt.inspect", {}, "prompt.instructions")).payload.text).not.toContain("USE-LOOPBACK-ONLY")
  })), 30_000)

test("ask, auto_edit and auto queue proposals and disabling invalidates outstanding automatic approvals", () =>
  withSessionDaemon(f => automatic(f, async ({ configure, calls, compact, history, auto, mode, model }) => {
    configure({ autoRefine: { enabled: true, cooldownMs: 0 } })
    const proposals = () => f.replay.filter(e => e.type === "harness.refine_proposal")
    const id = () => (proposals().at(-1)!.payload.proposals as { id: string }[])[0]!.id
    await compact()
    await until(() => proposals().length === 1, "ask proposal")
    expect(await history()).toEqual([])
    await compact()
    expect(calls).toHaveLength(1)
    await f.request("refine.apply", { id: id() }, "skills.state")
    expect((await history())[0]).toMatchObject({ automatic: true, target: "local/memory/fixture" })
    await mode("auto_edit")
    model.edits = [{ ...memory, id: "unapproved" }]
    await compact()
    await until(() => proposals().length === 2, "auto_edit proposal")
    const pending = id()
    await auto(false)
    expect((await f.request("refine.apply", { id: pending }, "error")).payload.message).toContain("Unknown")
    expect(await history()).toHaveLength(1)
    await mode("auto")
    await auto(true)
    await compact()
    await until(() => proposals().length === 3, "auto mode review")
    expect(calls).toHaveLength(3)
    await f.request("refine.reject", { id: id() }, "system.notice")
    expect(await history()).toHaveLength(1)
  })), 30_000)

test("a failed attempt cools down without retries, later boundaries coalesce and reject invalid batches", () =>
  withSessionDaemon(f => automatic(f, async ({ auto, configure, calls, model, compact, history, notices, mode }) => {
    await mode("full_access")
    configure({ autoRefine: { enabled: true } })
    model.fail = true
    await compact()
    await until(() => notices().some(n => n.includes("ModelFailed")), "failed attempt")
    await compact()
    await compact()
    expect(await auto()).toContain("pending=true running=false")
    expect(calls).toHaveLength(1)
    configure({ autoRefine: { enabled: true, cooldownMs: 0 } })
    model.fail = false
    model.edits = [memory, { ...memory, scope: "global", id: "wrong" }]
    await f.prompt("continue after cooldown")
    await until(() => notices().some(n => n.includes("InvalidAutomaticEdit")), "invalid batch")
    expect(calls).toHaveLength(2)
    expect(await history()).toEqual([])
    model.edits = []
    await compact()
    await until(() => notices().some(n => n.includes("no durable changes")), "empty plan")
    await f.prompt("no further request")
    expect(calls).toHaveLength(3)
    expect(await history()).toEqual([])
  })), 30_000)

test("a blocked helper never holds the turn and cannot save after preemption, permission change or opt-out", () =>
  withSessionDaemon(f => automatic(f, async ({ auto, configure, calls, compact, history, mode, model }) => {
    configure({ autoRefine: { enabled: true, cooldownMs: 0 } })
    await mode("full_access")
    for (const action of ["foreground", "plan", "off"]) {
      const gate = Promise.withResolvers<void>()
      model.hold = gate.promise
      const count = calls.length
      try {
        await compact()
        await until(() => calls.length > count, "blocked helper")
        expect(await auto()).toContain("running=true")
        if (action === "foreground") await f.prompt("foreground wins")
        else if (action === "plan") await mode("plan")
        else expect(await auto(false)).toContain("enabled=false")
        for (let i = 0; i < 100 && (await auto()).includes("running=true"); i++) await Bun.sleep(10)
        expect(await auto()).toContain("running=false")
      } finally { gate.resolve() }
      await mode("full_access")
      expect(await history()).toEqual([])
    }
    expect(calls).toHaveLength(3)
  })), 30_000)

test("editing the user master switch during an in-flight request prevents a late write", () =>
  withSessionDaemon(f => automatic(f, async ({ configure, calls, mode, model, compact, auto, history }) => {
    await mode("full_access")
    configure({ autoRefine: { enabled: true } })
    const gate = Promise.withResolvers<void>()
    model.hold = gate.promise
    try {
      await compact()
      await until(() => calls.length === 1, "in-flight automatic refinement")
      configure({ harnessRefinements: false, autoRefine: { enabled: true } })
    } finally { gate.resolve() }
    // Wait for the worker through the usage journal. Do not query refine.auto
    // here, since a disabled status check also cancels pending work.
    const trace = async () => (await f.request("session.trace", { session_id: "automatic" }, "session.trace_result"))
      .payload.entries as { type: string }[]
    for (let i = 0; i < 100 && (await trace()).filter(e => e.type === "usage").length < 3; i++) await Bun.sleep(20)
    expect((await trace()).filter(e => e.type === "usage")).toHaveLength(3)
    expect(await auto()).toContain("enabled=false")
    configure({ autoRefine: { enabled: false } })
    expect(await history()).toEqual([])
  })), 30_000)
