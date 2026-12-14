import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type Call = { instructions: string; model: string; input: { role: string; content?: string }[]; tools?: unknown[] }
type Options = { hold?: Promise<void>; fail?: boolean; empty?: boolean }
type Row = { type: string; summary: string; model: string; input_tokens?: number; details: { readFiles: string[]; modifiedFiles: string[] } }

async function fixture(run: (f: Fixture, model: Options, summaries: Call[], turns: Call[]) => Promise<void>) {
  const summaries: Call[] = []
  const turns: Call[] = []
  const model: Options = {}
  const mock = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as Call
    const helper = body.instructions.includes("Summarize a previous conversation branch")
    if (helper) {
      summaries.push(body)
      await model.hold
      if (model.fail) return new Response("model unavailable", { status: 503 })
    } else turns.push(body)
    const delta = helper ? model.empty ? "" : "BRANCH-NOTE-" + summaries.length + "\n<read-files>invented</read-files>" : "answer: " + body.input.at(-1)?.content
    const events = [{ type: "response.output_text.delta", delta },
      { type: "response.completed", response: { usage: { input_tokens: helper ? 157 : 3, output_tokens: 8 } } }]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  try {
    await withSessionDaemon(async f => {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test", model: "mock" }, "config.snapshot")
      await f.snapshot("session.create", { session_id: "original" })
      await f.prompt("shared prefix")
      await f.prompt("leave this path")
      await run(f, model, summaries, turns)
    })
  } finally { mock.stop(true) }
}

const tree = async (f: Fixture) => (await f.request("session.tree", {}, "session.tree_result")).payload
const trace = async (f: Fixture, session_id = "original") =>
  (await f.request("session.trace", { session_id }, "session.trace_result")).payload.entries as Row[]
async function move(f: Fixture, turn_id: number, options: Record<string, unknown>) {
  const [ev] = await Promise.all([
    f.request("session.tree", { action: "switch", turn_id, ...options }, "session.tree_switched"),
    f.waitForIdle(),
  ])
  return ev.payload
}

test("branch summaries use the divergent suffix, verified SDK paths and persist through replay and copy", () =>
  fixture(async (f, _, summaries, turns) => {
    const [base, old] = (await tree(f)).turns
    expect((await move(f, old.id, { summarize: true })).changed).toBe(false)
    await move(f, base.id, {})
    await f.prompt("alternative path")
    expect(summaries).toHaveLength(0)
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    writeFileSync(join(f.ws, "untouched"), "unchanged")
    writeFileSync(join(f.ws, "change"), "before")
    const [exec] = await Promise.all([
      f.request("prompt.submit", { text: '!fs.read("untouched")\nfs.read("change")\nfs.write("change", "after")' }, "ptc.exec_end"),
      f.waitForIdle(),
    ])
    expect(exec.payload.error || exec.payload.ok).toBe(true)
    const result = await move(f, old.id, { summarize: true, custom_instructions: "list the tests" })
    expect(result).toMatchObject({ changed: true, summarized: true, current_turn_id: old.id })
    expect(summaries).toHaveLength(1)
    expect(summaries[0]!.tools ?? []).toEqual([])
    const input = summaries[0]!.input[0]!.content
    expect(input).toContain("alternative path")
    expect(input).not.toContain("leave this path")
    expect(input).not.toContain("shared prefix")
    expect(input).toContain("## Outstanding Work")
    expect(input).toContain("Additional focus: list the tests")
    const entries = await trace(f)
    const record = entries.find(r => r.type === "branch_summary")!
    expect(record).toMatchObject({ model: "mock", summary_input_tokens: 157, summary_output_tokens: 8 })
    expect(record.details).toEqual({ readFiles: ["untouched"], modifiedFiles: ["change"] })
    expect(record.summary).toContain("<modified-files>\nchange\n</modified-files>")
    expect(record.summary).not.toContain("invented")
    expect(readFileSync(join(f.ws, "change"), "utf8")).toBe("after")
    expect(entries.filter(r => r.type === "usage" && r.input_tokens === 157)).toHaveLength(1)
    await f.restart()
    await f.snapshot("session.attach", { session_id: "original" })
    await f.prompt("after restart")
    const history = turns.at(-1)!.input.map(i => i.content)
    expect(history).toContain("leave this path")
    expect(history).not.toContain("alternative path")
    expect(history.filter(x => x?.includes("BRANCH-NOTE-1"))).toHaveLength(1)
    const doc = await f.request("session.transcript", {}, "session.transcript")
    expect(doc.payload.text).toContain("BRANCH-NOTE-1")
    const fork = await f.snapshot("session.fork")
    expect((await trace(f, fork.session_id!)).find(r => r.type === "branch_summary")?.details).toEqual(record.details)
    await f.request("session.export", { path: "branch.jsonl" }, "session.exported")
    const imported = await f.snapshot("session.import", { path: "branch.jsonl" })
    expect((await trace(f, imported.session_id!)).find(r => r.type === "branch_summary")?.details).toEqual(record.details)
    expect(summaries).toHaveLength(1)
  }), 45_000)

test("explicit summary on fork before a turn and tree copy after a turn changes only the copy's context", () =>
  fixture(async (f, _, summaries, turns) => {
    const [base, old] = (await tree(f)).turns
    writeFileSync(join(f.home, "settings.json"), JSON.stringify({ auxiliaryModel: "branch-helper", allowedModels: ["branch-helper"] }))
    const fork = await f.snapshot("session.fork", { turn_id: old.id, summarize: true, title: "review", custom_instructions: "only paths", replace_instructions: true })
    expect(fork.payload).toMatchObject({ title: "review", turn_count: 1, kernel_alive: false })
    expect(summaries).toHaveLength(1)
    expect(summaries[0]!.model).toBe("branch-helper")
    const input = summaries[0]!.input[0]!.content!
    expect(input).toContain("leave this path")
    expect(input).not.toContain("shared prefix")
    expect(input.endsWith("only paths")).toBe(true)
    expect(input).not.toContain("## Goal")
    await f.prompt("fresh")
    expect(turns.at(-1)!.model).toBe("mock")
    expect(turns.at(-1)!.input.some(i => i.content?.includes("BRANCH-NOTE-1"))).toBe(true)
    expect(turns.at(-1)!.input.map(i => i.content)).not.toContain("leave this path")
    await f.snapshot("session.attach", { session_id: "original" })
    expect((await tree(f)).current_turn_id).toBe(old.id)
    expect((await trace(f)).some(r => r.type === "branch_summary")).toBe(false)
    const copy = await f.snapshot("session.tree", { turn_id: base.id, summarize: true })
    expect(copy.payload.turn_count).toBe(1)
    expect((await trace(f, copy.session_id!)).some(r => r.summary?.includes("BRANCH-NOTE-2"))).toBe(true)
    await f.snapshot("session.attach", { session_id: "original" })
    expect(await move(f, old.id, { action: "edit", summarize: true })).toMatchObject({ editor_text: "leave this path", summarized: true })
    expect(summaries).toHaveLength(3)
  }), 35_000)

test("same connection cancels a real pending summary and model failures leave the selected branch unchanged", () =>
  fixture(async (f, model, summaries) => {
    const [base, old] = (await tree(f)).turns
    const opts = { turn_id: base.id, action: "switch", summarize: true }
    for (const cancel of ["stream.interrupt", "session.branch_summary.abort"]) {
      const gate = Promise.withResolvers<void>()
      model.hold = gate.promise
      const count = summaries.length
      try {
        const idle = f.waitForIdle()
        await f.request("session.tree", opts, "daemon.status")
        for (let i = 0; i < 200 && summaries.length === count; i++) await Bun.sleep(10)
        expect(summaries.length).toBe(count + 1)
        const stopped = await f.request(cancel, {}, "session.tree_switched")
        expect(stopped.payload).toMatchObject({ changed: false, cancelled: true })
        await idle
      } finally { gate.resolve() }
      expect((await tree(f)).current_turn_id).toBe(old.id)
    }
    for (const failure of ["fail", "empty"] as const) {
      model[failure] = true
      const [ev] = await Promise.all([f.request("session.tree", opts, "error"), f.waitForIdle()])
      expect(ev.payload.message).toContain("Branch summary failed")
      model[failure] = false
      expect((await tree(f)).current_turn_id).toBe(old.id)
    }
    expect(summaries).toHaveLength(4)
    expect((await trace(f)).some(r => r.type === "branch_summary")).toBe(false)
    expect((await f.request("session.tree", { ...opts, replace_instructions: true }, "error")).payload.message).toContain("MissingSummaryInstructions")
    expect((await f.request("session.tree", { ...opts, summarize: false, custom_instructions: "ignored" }, "error")).payload.message).toContain("SummarizeFlagRequired")
    await f.prompt("continue original")
  }), 35_000)
