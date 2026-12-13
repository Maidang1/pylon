import { expect, test } from "bun:test"
import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

const start = "trace.span_start"
const end = "trace.span_end"
type Payload = {
  id?: string
  exec_id?: string
  span_id: number
  parent_span_id?: number
  call_id?: string
  name?: string
  kind?: string
  status?: string
}
type Entry = { type: string; id: number; parent_id: number | null; event?: string; payload: Payload }

test("live and restarted traces retain the originating cell for late Python and MCP calls", async () => {
  // The task created by cell one can only make its host call during cell two.
  const codes = [
    "import asyncio\ngate = asyncio.Event()\nasync def later():\n    await gate.wait()\n    return fs.exists('.')\nlate = asyncio.create_task(later())",
    "gate.set()\nassert await late\nawait mcp.call('mock', 'read_item', {'id': 'ok'})",
  ]
  const model = Bun.serve({
    port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: Array<{ type?: string }> }
      const events: unknown[] = []
      if (input.at(-1)?.type === "function_call_output") {
        events.push({ type: "response.output_text.delta", delta: "finished" })
      } else {
        for (const [i, code] of codes.entries()) {
          const item = { type: "function_call", id: `fc${i}`, call_id: `call${i}`, name: "python_repl", arguments: JSON.stringify({ code }) }
          events.push({ type: "response.output_item.done", item })
        }
      }
      events.push({ type: "response.completed", response: { usage: { input_tokens: 11, output_tokens: 7 } } })
      return new Response(events.map(ev => `data: ${JSON.stringify(ev)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } })
    },
  })
  try {
    await withSessionDaemon(async ({ home, ws, restart, snapshot, request, replay }) => {
      const path = join(home, "config.json")
      const cfg = JSON.parse(readFileSync(path, "utf8"))
      cfg.base_url = `http://127.0.0.1:${model.port}/v1`
      cfg.mcpServers = { mock: { command: process.execPath, args: ["run", join(import.meta.dir, "fixtures/mock_mcp_server.ts")] } }
      writeFileSync(path, JSON.stringify(cfg))
      await restart()
      const session_id = "span-chain"
      await snapshot("session.create", { session_id })
      await request("mode.set", { mode: "full_access" }, "mode.changed")
      await request("prompt.submit", { text: "Run the two cells" }, "turn.finished")
      const frames = replay.filter(ev => ev.type === start || ev.type === end)
      for (const frame of frames.filter(ev => ev.type === start)) {
        expect(frame.payload.span_id).toBeGreaterThan(0)
        expect(frame.seq).toBe(frame.payload.span_id + 1)
      }
      const starts = frames.filter(ev => ev.type === start).map(ev => ev.payload as Payload)
      const ids = starts.map(p => p.span_id)
      expect(ids.every(Number.isSafeInteger)).toBe(true)
      expect(ids).toEqual([...new Set(ids)].sort((a, b) => a - b))
      const turn = starts.find(p => p.kind === "Turn")!
      const [first, second] = starts.filter(p => p.kind === "ModelStep")
      expect(turn.parent_span_id ?? null).toBeNull()
      expect(first?.parent_span_id).toBe(turn.span_id)
      expect(second?.parent_span_id).toBe(turn.span_id)
      const cells = starts.filter(p => p.kind === "ToolExecution")
      expect(cells.map(p => [p.parent_span_id, p.call_id])).toEqual([[first!.span_id, "call0"], [first!.span_id, "call1"]])
      expect(starts.find(p => p.name === "fs.exists")?.parent_span_id).toBe(cells[0]!.span_id)
      const execs = replay.filter(ev => ev.type === "ptc.exec_start")
      expect(replay.find(ev => ev.type === "host.call" && ev.payload.tool === "fs.exists")?.payload.exec_id).toBe(execs[0]!.payload.id)
      expect(replay.find(ev => ev.type === "mcp.call_start")?.payload.exec_id).toBe(execs[1]!.payload.id)
      const mcpHost = starts.find(p => p.name === "mcp.call")!
      expect(mcpHost.parent_span_id).toBe(cells[1]!.span_id)
      expect(starts.find(p => p.kind === "MCP")).toMatchObject({ parent_span_id: mcpHost.span_id, name: "mock.read_item" })
      const ends = frames.filter(ev => ev.type === end)
      expect(ends.map(ev => ev.payload.span_id).sort((a, b) => a - b)).toEqual(ids)
      expect(ends.every(ev => ev.payload.status === "completed" && ev.payload.duration_ms >= 0)).toBe(true)

      await restart()
      const trace = await request("session.trace", { session_id }, "session.trace_result")
      const entries = trace.payload.entries as Entry[]
      expect(entries.filter(e => e.event === start || e.event === end).map(e => [e.id, e.event, e.payload]))
        .toEqual(frames.map(e => [e.seq, e.type, e.payload as Payload]))
      for (const [i, entry] of entries.entries()) expect(entry.parent_id).toBe(entries[i - 1]?.id ?? null)
      await snapshot("session.attach", { session_id })
      expect(replay.filter(ev => ev.type === start || ev.type === end)).toEqual(frames)
      for (const path of [null, "mcp.jsonl", "legacy.jsonl"]) {
        if (path === "mcp.jsonl") await request("session.export", { path }, "session.exported")
        if (path === "legacy.jsonl") {
          const [header, ...lines] = readFileSync(join(ws, "mcp.jsonl"), "utf8").split("\n")
          const { format, title } = JSON.parse(header!)
          writeFileSync(join(ws, path), [JSON.stringify({ format, title, version: 1 }), ...lines].join("\n"))
        }
        const copy = path ? await snapshot("session.import", { path }) : await snapshot("session.fork")
        const result = await request("session.trace", { session_id: copy.session_id }, "session.trace_result")
        const rows = result.payload.entries as Entry[]
        const parents = rows.filter(e => e.event === "ptc.exec_start")
        expect(parents[1]!.payload.id).toStartWith(copy.session_id + "/")
        expect(rows.find(e => e.event === "mcp.call_start")!.payload.exec_id).toBe(parents[1]!.payload.id)
        expect(rows.find(e => e.event === "mcp.call_end")!.payload.exec_id).toBe(parents[1]!.payload.id)
      }
    })
  } finally {
    model.stop(true)
  }
}, 30_000)

test("fork, portable import and restart keep span ancestry and allocate higher IDs", async () => {
  await withSessionDaemon(async ({ prompt, request, snapshot, restart }) => {
    const original = "span-copies"
    const starts = async (id: string) => {
      const { payload } = await request("session.trace", { session_id: id }, "session.trace_result")
      return (payload.entries as Entry[]).filter(e => e.event === start).map(e => e.payload)
    }
    await snapshot("session.create", { session_id: original })
    await prompt("first")
    const before = await starts(original)
    expect(before.map(p => p.kind)).toEqual(["Turn", "ModelStep"])
    await restart()
    await snapshot("session.attach", { session_id: original })
    await prompt("second")
    const after = await starts(original)
    expect(after.slice(0, 2)).toEqual(before)
    expect(after[2]!.span_id).toBeGreaterThan(before[1]!.span_id)
    await request("session.export", { path: "session.jsonl" }, "session.exported")
    for (const cmd of ["session.fork", "session.import"]) {
      const copy = await snapshot(cmd, cmd === "session.import" ? { path: "session.jsonl" } : {})
      const id = copy.session_id!
      const copied = await starts(id)
      expect(copied).toEqual(after)
      expect(copied[1]!.parent_span_id).toBe(copied[0]!.span_id)
      expect(copied[3]!.parent_span_id).toBe(copied[2]!.span_id)
      await prompt("on copy")
      const extended = await starts(id)
      expect(extended.slice(0, 4)).toEqual(copied)
      expect(extended[4]!.span_id).toBeGreaterThan(Math.max(...copied.map(p => p.span_id)))
      expect(extended[5]!.parent_span_id).toBe(extended[4]!.span_id)
    }
  })
}, 30_000)

test("a compacted journal copy resumes above its retained span IDs", async () => {
  await withSessionDaemon(async ({ home, ws, snapshot, prompt, request }) => {
    const session_id = "compact-span-ids"
    const rows = [
      { type: "session", id: session_id, workspace: ws },
      { type: "event", id: 1, parent_id: null, event: start, payload: { span_id: 900, kind: "Turn", name: "Prior turn", ts_ms: 1 } },
      { type: "event", id: 2, parent_id: 1, event: end, payload: { span_id: 900, status: "completed", ts_ms: 2, duration_ms: 1 } },
    ]
    mkdirSync(join(home, "sessions"), { recursive: true })
    writeFileSync(join(home, "sessions", session_id + ".jsonl"), rows.map(row => JSON.stringify(row)).join("\n") + "\n")
    await snapshot("session.attach", { session_id })
    await prompt("continue")
    const { payload } = await request("session.trace", { session_id }, "session.trace_result")
    const starts = (payload.entries as Entry[]).filter(row => row.event === start)
    expect(starts[0]!.payload.span_id).toBe(900)
    expect(starts[1]!.payload.span_id).toBeGreaterThan(900)
    expect(starts[1]!.id).toBe(starts[1]!.payload.span_id + 1)
  })
}, 30_000)

test("fork and import retain the source sequence even when the selected rows end earlier", async () => {
  await withSessionDaemon(async ({ home, ws, snapshot, request, prompt }) => {
    const session_id = "sparse-source"
    const rows = [
      { type: "session", id: session_id, workspace: ws },
      { type: "event", id: 3, parent_id: null, event: start, payload: { span_id: 2, kind: "Turn", name: "Prior turn", ts_ms: 1 } },
      { type: "event", id: 4, parent_id: 3, event: end, payload: { span_id: 2, status: "completed", ts_ms: 2, duration_ms: 1 } },
      { type: "session_info", id: 700, parent_id: 4, title: "Renamed" },
    ]
    mkdirSync(join(home, "sessions"), { recursive: true })
    writeFileSync(join(home, "sessions", session_id + ".jsonl"), rows.map(row => JSON.stringify(row)).join("\n") + "\n")
    await snapshot("session.attach", { session_id })
    await request("session.export", { path: "sparse.jsonl" }, "session.exported")
    const [header, ...entries] = readFileSync(join(ws, "sparse.jsonl"), "utf8").trimEnd().split("\n")
    const metadata = JSON.parse(header!)
    expect(metadata.sequence_high_water).toBeGreaterThanOrEqual(700)
    writeFileSync(join(ws, "v1.jsonl"), [JSON.stringify({ format: metadata.format, version: 1, title: metadata.title }), ...entries].join("\n") + "\n")
    for (const path of [null, "sparse.jsonl", "v1.jsonl"]) {
      const copy = path ? await snapshot("session.import", { path }) : await snapshot("session.fork")
      await prompt("continue on copy")
      const { payload } = await request("session.trace", { session_id: copy.session_id }, "session.trace_result")
      const starts = (payload.entries as Entry[]).filter(row => row.event === start)
      expect(starts[0]!.payload.span_id).toBe(2)
      expect(starts[1]!.payload.span_id).toBeGreaterThan(path === "v1.jsonl" ? 2 : 700)
    }
  })
}, 30_000)

test("an unfinished host call can end after undo without consuming redo on reload", async () => {
  await withSessionDaemon(async ({ home, ws, snapshot, request }) => {
    const session_id = "late-finish"
    const rows = [
      { type: "session", id: session_id, workspace: ws },
      { type: "turn", id: 1, parent_id: null, op: "prompt", label: "first" },
      { type: "event", id: 2, parent_id: 1, event: start, payload: { span_id: 1, kind: "Turn", name: "Prompt", ts_ms: 1 } },
      { type: "event", id: 3, parent_id: 2, event: start, payload: { span_id: 2, parent_span_id: 1, kind: "ToolExecution", name: "Python", ts_ms: 2 } },
      { type: "event", id: 4, parent_id: 3, event: start, payload: { span_id: 3, parent_span_id: 2, kind: "HostCall", name: "sh.run", ts_ms: 2 } },
      { type: "undo", id: 5, parent_id: null, target: 1, from_leaf: 4, notice: "Rewound" },
      { type: "event", id: 6, parent_id: 5, event: end, payload: { span_id: 3, status: "interrupted", duration_ms: 5, ts_ms: 7 } },
      { type: "event", id: 7, parent_id: 6, event: "host.call", payload: { exec_id: "exec-1", tool: "sh.run", ok: false, duration_ms: 5 } },
    ]
    mkdirSync(join(home, "sessions"), { recursive: true })
    writeFileSync(join(home, "sessions", session_id + ".jsonl"), rows.map(row => JSON.stringify(row)).join("\n") + "\n")
    await snapshot("session.attach", { session_id })
    expect((await request("turn.list", {}, "turn.list_result")).payload.redo_available).toBe(true)
  })
}, 30_000)
