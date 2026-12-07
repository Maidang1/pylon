import { expect, test } from "bun:test"
import { buildTrace, type TraceEntry } from "../src/trace/history"

function event(id: number, name: string, payload: Record<string, unknown>, parent = id - 1): TraceEntry {
  return { type: "event", id, parent_id: parent, ts_ms: id * 10, event: name, payload }
}
const turn: TraceEntry = { type: "turn", id: 1, parent_id: null, label: "Run the tests" }

test("a failure, a successful retry, and a later user correction retain their own evidence", () => {
  const rows = [turn,
    event(2, "user.message", { text: "Run the tests\nUse the project environment" }),
    event(3, "ptc.exec_start", { id: "cell-1", code: "run_tests()" }),
    event(4, "mcp.call_start", { id: "call-1", server: "ci", tool: "test", args_summary: "{}" }),
    event(5, "mcp.call_end", { id: "call-1", ok: false, error: "Unknown suite", duration_ms: 0 }),
    event(6, "ptc.exec_end", { id: "cell-1", ok: false, error: "HostCallError", duration_ms: 50 }),
    event(7, "ptc.exec_start", { id: "cell-2", code: "print(test_package())" }),
    event(8, "ptc.exec_end", { id: "cell-2", ok: true, stdout: "6 passed", duration_ms: 12 }),
    event(9, "llm.text_done", { text: "All six passed." }),
    { ...turn, id: 10, parent_id: 9, label: "The full repository" },
    event(11, "user.message", { text: "I meant the full repository" }),
    event(12, "llm.text_done", { text: "I will run all suites." }),
  ]
  const { steps } = buildTrace(rows)
  expect(steps.map(s => s.id)).toEqual([1, 2, 3, 4, 7, 9, 10, 11, 12])
  expect(steps[1]?.fields[0]?.text).toBe("Run the tests\nUse the project environment")
  expect(steps[2]).toMatchObject({ status: "failed", endId: 6, kind: "python", durationMs: 50 })
  expect(steps[3]).toMatchObject({ status: "failed", endId: 5, kind: "mcp", durationMs: 0 })
  expect(steps[2]?.nextActionId).toBe(7)
  expect(steps[5]?.nextActionId).toBeUndefined()
  expect(steps[4]).toMatchObject({ status: "ok", fields: [{ label: "Code", text: "print(test_package())" }, { label: "Stdout", text: "6 passed" }] })
  expect(steps.at(-2)).toMatchObject({ turn: 10, kind: "user", title: "I meant the full repository" })
})

test("walks ancestry in append order through hidden entries and isolates results across a rewind", () => {
  const rows: TraceEntry[] = [turn, event(2, "shell.exec_start", { id: "same", command: "bun test", cwd: "/repo" }),
    event(3, "shell.exec_end", { id: "same", timed_out: true, exit_code: -1, stderr: "time limit" }),
    { type: "usage", id: 7, parent_id: 3 }, { type: "undo", id: 4, parent_id: null, notice: "Returned to before turn 1" },
    { ...turn, id: 5, parent_id: 4 }, event(6, "shell.exec_start", { id: "same", command: "bun test tests" }),
  ]
  const current = buildTrace(rows)
  expect(current.branches).toEqual([{ leaf: 6, current: true }, { leaf: 7, current: false }])
  expect(current.steps.map(step => step.id)).toEqual([4, 5, 6])
  expect(current.steps.at(-1)?.status).toBe("incomplete")
  const previous = buildTrace(rows, 7)
  expect(previous.steps.map(step => step.id)).toEqual([1, 2])
  expect(previous.steps.at(-1)).toMatchObject({ status: "timeout", fields: [
    { label: "Command", text: "bun test" }, { label: "Directory", text: "/repo" },
    { label: "Exit code", text: "-1" }, { label: "Stderr", text: "time limit" },
  ] })
  expect(() => buildTrace(rows, 2)).toThrow("leaf")
  expect(buildTrace([])).toEqual({ currentLeaf: null, selectedLeaf: null, branches: [], steps: [],
    context: { compactions: 0, historyItems: 0, historyBytes: 0, usage: { inputTokens: null, outputTokens: null } }, problems: [],
  })
})

test("replays compactions on the selected branch, including the previous summary and later context", () => {
  const rows: TraceEntry[] = [turn, event(2, "user.message", { text: "Keep the staging path" }),
    { type: "item", id: 3, parent_id: 2, context_bytes: 36, context_kind: "user" },
    { type: "item", id: 4, parent_id: 3, context_bytes: 400, context_kind: "function_call_output" },
    { type: "usage", id: 5, parent_id: 4, input_tokens: 60, output_tokens: 9 },
    { type: "compaction", id: 6, parent_id: 5, summary: "The staging path is /stage", context_bytes: 80 },
    { ...turn, id: 7, parent_id: 6 }, event(8, "user.message", { text: "Deploy there" }),
    { type: "item", id: 9, parent_id: 8, context_bytes: 32, context_kind: "user" },
    event(10, "ptc.exec_start", { id: "deploy", code: "deploy('/stage')" }),
    event(11, "ptc.exec_end", { id: "deploy", ok: true }),
    { type: "usage", id: 12, parent_id: 11, input_tokens: 14, output_tokens: 0 },
    { type: "compaction", id: 13, parent_id: 12, trigger: "manual", focus: "retain deployment details", summary: "Deploy /stage",
      before_items: 2, before_bytes: 112, after_bytes: 150, summary_input_tokens: 14, summary_output_tokens: 0 },
    { type: "undo", id: 14, parent_id: 6, notice: "rewound", context_bytes: 38 },
    { type: "usage", id: 15, parent_id: 14, input_tokens: 3 },
  ]
  const old = buildTrace(rows, 13)
  expect(old.context).toEqual({ compactions: 2, historyBytes: 150, historyItems: 1, usage: { inputTokens: 74, outputTokens: 9 } })
  expect(old.steps.find(s => s.id === 6)).toMatchObject({ kind: "compaction", fields: [{ label: "Summary", text: "The staging path is /stage" }],
    compaction: { beforeBytes: 436, afterBytes: 80, beforeItems: 2, sizeSource: "reconstructed", sourceUserIds: [2], followingActionId: 10,
      contributors: [{ label: "Tool outputs", bytes: 400, items: 1 }, { label: "User-role messages", bytes: 36, items: 1 }] },
  })
  expect(old.steps.find(s => s.id === 10)?.contextCompactionId).toBe(6)
  expect(old.steps.find(s => s.id === 13)?.compaction).toMatchObject({ previousId: 6, trigger: "manual", focus: "retain deployment details",
    sizeSource: "recorded", beforeItems: 2, beforeBytes: 112, afterBytes: 150, inputTokens: 14, outputTokens: 0, sourceUserIds: [8],
    contributors: [{ label: "Previous summary", bytes: 80, items: 1 }, { label: "User-role messages", bytes: 32, items: 1 }] })
  const rewound = buildTrace(rows)
  expect(rewound.context).toEqual({ compactions: 1, historyBytes: 118, historyItems: 2, usage: { inputTokens: 63, outputTokens: null } })
  expect(rewound.steps.find(s => s.id === 6)?.compaction?.followingActionId).toBeUndefined()
})

test("missing legacy metrics stay unknown and an automatic compaction starts a measured history", () => {
  const { steps, context } = buildTrace([
    { type: "item", id: 1, parent_id: null },
    { type: "compaction", id: 2, parent_id: 1, summary: "Older summary" },
    { type: "compaction", id: 3, parent_id: 2, summary: "New summary", trigger: "automatic",
      before_bytes: 1200, after_bytes: 100, before_items: 1, threshold_bytes: 1000 },
    { type: "item", id: 4, parent_id: 3, context_kind: "user", context_bytes: 254 },
  ])
  const legacy = steps[0]?.compaction
  expect(legacy).toMatchObject({ sizeSource: "unavailable", beforeItems: 1, contributors: [{ label: "Other items", items: 1, bytes: null }] })
  expect(legacy?.trigger).toBeUndefined()
  expect(legacy?.beforeBytes).toBeUndefined()
  expect(legacy?.followingActionId).toBeUndefined()
  expect(steps[1]?.compaction).toMatchObject({ trigger: "automatic", thresholdBytes: 1000, beforeBytes: 1200, afterBytes: 100 })
  expect(context).toEqual({ compactions: 2, historyBytes: 354, historyItems: 2, usage: { inputTokens: null, outputTokens: null } })
})

test("the first agent action after compaction skips direct Python but includes literal prompts starting with !", () => {
  const rows: TraceEntry[] = [{ type: "compaction", id: 1, parent_id: null, summary: "Continue from here" },
    { ...turn, id: 2, parent_id: 1 }, event(3, "user.message", { text: "!print(42)" }),
    event(4, "ptc.exec_start", { code: "print(42)", id: "direct" }),
    event(5, "mcp.call_start", { id: "nested" }), event(6, "mcp.call_end", { id: "nested", ok: true }),
    event(7, "ptc.exec_end", { id: "direct", ok: true }),
    { ...turn, id: 8, parent_id: 7 }, event(9, "user.message", { text: "!print(42)" }),
    { type: "item", id: 10, parent_id: 9, context_kind: "user", context_bytes: 39 },
    event(11, "ptc.exec_start", { code: "print(42)", id: "model" }),
  ]
  const { steps } = buildTrace(rows)
  expect(steps[0]?.compaction?.followingActionId).toBe(11)
  expect(steps.find(s => s.id === 5)?.userInitiated).toBe(true)
  expect(steps.find(s => s.id === 3)?.nextActionId).toBeUndefined()
  expect(steps.find(s => s.id === 9)?.nextActionId).toBe(11)
})
