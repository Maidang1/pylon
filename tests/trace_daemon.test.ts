import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("trace reads every branch of an unindexed journal in append order without attaching or repairing it", async () => {
  await withSessionDaemon(async ({ home, ws, request, replay }) => {
    const id = "historical"
    const header = { type: "session", id, workspace: ws }
    const turn = { id: 2, type: "turn", parent_id: null, ts_ms: 101, label: "inspect", op: "prompt" }
    const item = { id: 3, type: "item", parent_id: 2, ts_ms: 102 }
    const modelItem = { role: "user", content: [
      { type: "input_text", text: "private café" },
      { type: "input_image", image_url: "data:image/png;base64,QUJD" },
    ] }
    const output = { id: 4, type: "item", parent_id: 3, ts_ms: 102 }
    const toolItem = { type: "function_call_output", role: "tool", call_id: "call-1", output: "private tool output" }
    const event = { id: 6, type: "event", parent_id: 4, ts_ms: 103, event: "llm.text_done", payload: { text: "answer" } }
    const python = { id: 12, type: "event", parent_id: 6, ts_ms: 103, event: "ptc.exec_end", payload: { id: "run-1", ok: true, stdout: "done" } }
    const compaction = { id: 7, type: "compaction", parent_id: 12, ts_ms: 103, summary: "prior discussion" }
    const undo = { id: 5, type: "undo", parent_id: null, ts_ms: 100, target: 2, from_leaf: 7, notice: "Rewound to the start." }
    const redo = { id: 8, type: "redo", parent_id: 7, ts_ms: 104, undo: 5, notice: "Restored the previous conversation." }
    const info = { id: 9, type: "session_info", parent_id: 8, ts_ms: 105 }
    const usage = { id: 10, type: "usage", parent_id: 9, ts_ms: 106, input_tokens: 12, output_tokens: 0 }
    const other = { id: 11, type: "annotation", parent_id: 10, ts_ms: 107 }
    const rows = [
      header, turn, { ...item, item: modelItem }, { ...output, item: toolItem }, event,
      { ...python, payload: { ...python.payload, vars: [{ name: "private", value: 42 }] } }, compaction, undo, redo,
      { ...info, title: "old title" }, { ...usage, detail: "private" }, { ...other, detail: "private" },
    ]
    const journal = rows.map(row => JSON.stringify(row).replace('"item":{', '"item": {  ')).join("\n") + '\n{"type":"event",'
    const path = join(home, "sessions", `${id}.jsonl`)
    writeFileSync(path, journal)

    const result = await request("session.trace", { session_id: id }, "session.trace_result")
    expect(result.session_id).toBe(id)
    const messageBytes = (role: string, content: string) => Buffer.byteLength(JSON.stringify({ role, content }))
    const itemBytes = Buffer.byteLength(JSON.stringify(modelItem)) - Buffer.byteLength("png;base64,QUJD")
    expect(result.payload.entries).toEqual([
      turn, { ...item, context_bytes: itemBytes, context_kind: "user" },
      { ...output, context_bytes: Buffer.byteLength(JSON.stringify(toolItem)), context_kind: "function_call_output" },
      event, python,
      {
        ...compaction,
        context_bytes: messageBytes("user", `[Summary of the earlier conversation]\n${compaction.summary}`),
        after_items: 1,
        summary_bytes: messageBytes("user", `[Summary of the earlier conversation]\n${compaction.summary}`),
        retained_items: 0,
        retained_bytes: 0,
        native_bytes: 0,
      },
      { ...undo, context_bytes: messageBytes("developer", undo.notice) },
      { ...redo, context_bytes: messageBytes("developer", redo.notice) }, info, usage, other,
    ])
    expect(readFileSync(path, "utf8")).toBe(journal)
    expect(replay.some(ev => ev.type === "session.attached")).toBe(false)
    // Only an unattached connection can select a workspace.
    const selected = await request("workspace.select", { path: ws }, "workspace.selected")
    expect(selected.payload.session_trace).toBe(true)
  })
})

test("approval decisions survive restart and trace keeps the originating command", async () => {
  await withSessionDaemon(async ({ snapshot, request, restart, replay }) => {
    const session_id = "approvals"
    await snapshot("session.create", { session_id })
    const decisions = []
    for (const decision of ["allow", "reject"]) {
      const command = "echo " + decision
      const req = await request("prompt.submit", { text: `!sh.run("${command}", escalate=True)` }, "approval.request")
      const call_id = req.payload.call_id
      await request("approval.resolve", { call_id, decision }, "daemon.status")
      decisions.push({ session_id, call_id, kind: "sh.run", command, ...(req.payload.path ? { path: req.payload.path } : {}), decision, source: "user" })
    }
    await restart()
    const trace = await request("session.trace", { session_id }, "session.trace_result")
    expect(trace.payload.entries.filter((row: { event?: string }) => row.event?.startsWith("approval."))
      .map((row: { event: string; payload: unknown }) => [row.event, row.payload])).toEqual(
      decisions.map(payload => ["approval.resolved", payload]))
    await snapshot("session.attach", { session_id })
    expect(replay.filter(ev => ev.type === "approval.resolved").map(ev => ev.payload)).toEqual(decisions)
    expect(replay.some(ev => ev.type === "approval.request")).toBe(false)
  })
}, 30_000)

test("focused compaction persists the history sizes and the summary request's usage", async () => {
  await withSessionDaemon(async ({ snapshot, prompt, request, restart, modelInputs, replay }) => {
    const session_id = "compacted"
    await snapshot("session.create", { session_id })
    await prompt("remember the café path")
    const before = (await snapshot("session.inspect")).payload
    const focus = "retain paths"
    const { summary } = (await request("compact.run", { focus }, "compact.summary")).payload
    await restart()
    const after = (await snapshot("session.attach", { session_id })).payload
    expect(modelInputs.at(-1)?.at(-1)).toEqual({ role: "user", content: focus })
    expect(after.total_tokens - before.total_tokens).toBe(3)

    expect(replay.find(ev => ev.type === "compact.summary")?.payload).toEqual({ summary })
    const trace = await request("session.trace", { session_id }, "session.trace_result")
    const entries: Array<{ type: string }> = trace.payload.entries
    const compactions = entries.filter(row => row.type === "compaction")
    expect(compactions).toHaveLength(1)
    expect(compactions[0]).toMatchObject({
      summary, trigger: "manual", focus, before_bytes: before.history_bytes, before_items: 2,
      after_bytes: after.history_bytes, summary_input_tokens: 1, summary_output_tokens: 2,
    })
    expect(compactions[0]).not.toHaveProperty("threshold_bytes")
    expect(compactions[0]).not.toHaveProperty("context_bytes")
    expect(entries.filter(row => row.type === "usage")).toHaveLength(modelInputs.length)
  })
}, 15_000)

test("a running root's trace is a prefix of its durable history and leaves the selected session alone", async () => {
  await withSessionDaemon(async ({ home, ws, request, snapshot, restart }) => {
    const id = "running"
    const trace = async () => (await request("session.trace", { session_id: id }, "session.trace_result")).payload.entries
    await snapshot("session.create", { session_id: id })
    expect(await trace()).toEqual([])
    expect(existsSync(join(home, "sessions", `${id}.jsonl`))).toBe(false)

    let finished
    const worker = new DaemonClient({ socketPath: join(dirname(home), "daemon.sock"), homeDir: home, workspace: ws, autoSpawn: false })
    try {
      await worker.connect()
      const attached = worker.waitForEvent(ev => ev.type === "session.snapshot" && ev.session_id === id)
      worker.attachSession(id)
      await attached
      await snapshot("session.create", { session_id: "selected" })

      // Hold the shell open so the reader sees the persisted start before the end.
      const command = "while [ ! -f trace-release ]; do sleep 0.05; done"
      const start = worker.waitForEvent(ev => ev.type === "shell.exec_start")
      worker.execShell(command)
      const started = await start
      let during
      try {
        during = await trace()
        expect(during.at(-1)).toMatchObject({ id: started.seq, type: "event", event: "shell.exec_start", payload: { command } })
      } finally {
        const idle = worker.waitForEvent(ev => ev.type === "daemon.status" && ev.payload.state === "idle")
        writeFileSync(join(ws, "trace-release"), "")
        await idle
      }
      finished = await trace()
      expect(finished.slice(0, during.length)).toEqual(during)
      expect(finished).toContainEqual(expect.objectContaining({ event: "shell.exec_end", payload: expect.objectContaining({ command, exit_code: 0 }) }))
      expect((await snapshot("session.inspect")).session_id).toBe("selected")
    } finally {
      worker.close()
    }

    await restart()
    expect(await trace()).toEqual(finished)
    expect((await request("session.list", {}, "session.list_result")).payload.sessions).toContainEqual(expect.objectContaining({ id, attached: false }))
  })
}, 30_000)

test("trace requires a root ID in the connection's workspace and creates no default session", async () => {
  await withSessionDaemon(async ({ home, ws, request, replay }) => {
    const sessions = join(home, "sessions")
    const childDir = join(home, "session-artifacts", "parent", "rlm")
    mkdirSync(childDir, { recursive: true })
    const header = (id: string, workspace: string, parent_id: string | null) => JSON.stringify({ type: "session", id, workspace, parent_id }) + "\n"
    writeFileSync(join(childDir, "child.jsonl"), header("child", ws, "parent"))
    writeFileSync(join(sessions, "foreign.jsonl"), header("foreign", home, null))
    const before = readdirSync(sessions).sort()
    for (const session_id of ["child", "foreign", "missing", "latest"]) {
      const reply = await request("session.trace", { session_id }, "error")
      expect(reply.payload.message).toContain("Unknown session")
    }
    for (const payload of [{}, { session_id: "../foreign" }]) {
      expect((await request("session.trace", payload, "error")).type).toBe("error")
    }
    expect(replay.some(ev => ev.type === "session.attached")).toBe(false)
    expect(readdirSync(sessions).sort()).toEqual(before)
    await request("workspace.select", { path: home }, "workspace.selected")
    expect((await request("session.trace", { session_id: "foreign" }, "session.trace_result")).payload.entries).toEqual([])
  })
})
