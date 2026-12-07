/** Journal entries arrive in append order, including ancestry for non-display entries. */
export interface TraceEntry {
  type: string
  id: number
  parent_id: number | null
  ts_ms?: number
  event?: string
  payload?: Record<string, unknown>
  label?: string
  notice?: string
  summary?: string
  trigger?: "automatic" | "manual"
  focus?: string
  before_items?: number
  before_bytes?: number
  after_bytes?: number
  threshold_bytes?: number
  context_bytes?: number
  context_kind?: string
  input_tokens?: number
  output_tokens?: number
  summary_input_tokens?: number
  summary_output_tokens?: number
}

type Tool = "python" | "shell" | "mcp"
type Kind = Tool | "user" | "assistant" | "reasoning" | "error" | "notice" | "compaction" | "turn" | "undo" | "redo" | "skipped"
type Field = { label: string; text: string }
type Contributor = { label: string; items: number; bytes: number | null }
type History = { items: number; bytes: number | null; contributors: Map<string, Contributor> }

interface Compaction {
  contributors: Contributor[]
  trigger?: TraceEntry["trigger"]
  focus?: string
  beforeItems: number
  beforeBytes?: number
  afterBytes?: number
  sizeSource: "recorded" | "reconstructed" | "unavailable"
  thresholdBytes?: number
  inputTokens?: number
  outputTokens?: number
  previousId?: number
  sourceUserIds: number[]
  followingActionId?: number
}

/** An SDK call made from inside a Python cell (`host.call`). */
export interface HostCall {
  id: number
  tool: string
  summary?: string
  ok: boolean
  exitCode?: number
  timedOut?: boolean
  durationMs?: number
  error?: string
}

/** How a model loop ended (`turn.outcome`). */
export interface TurnOutcome {
  outcome: string
  modelSteps?: number
  durationMs?: number
  goalSignal?: string
  budgetExhausted?: boolean
}

export interface TraceStep {
  id: number
  turn: number | null
  time: number | null
  kind: Kind
  title: string
  fields: Field[]
  status?: "ok" | "failed" | "timeout" | "incomplete" | "skipped"
  userInitiated?: boolean
  durationMs?: number
  endId?: number
  nextActionId?: number
  compaction?: Compaction
  contextCompactionId?: number
  hostCalls?: HostCall[]
  truncated?: boolean
  outcomes?: TurnOutcome[]
}

type Severity = "high" | "medium" | "low"

/** A step the scan flags as worth inspecting when looking for agent mistakes. */
export interface Problem {
  rule: string
  severity: Severity
  stepId: number
  title: string
  detail?: string
}

const toolEvents: Record<string, [Tool, "start" | "end"]> = {
  "ptc.exec_start": ["python", "start"], "ptc.exec_end": ["python", "end"],
  "shell.exec_start": ["shell", "start"], "shell.exec_end": ["shell", "end"],
  "mcp.call_start": ["mcp", "start"], "mcp.call_end": ["mcp", "end"],
}

function fields(values: Record<string, unknown>): Field[] {
  return Object.entries(values).flatMap(([label, value]) =>
    (typeof value === "string" && value.length > 0) || typeof value === "number"
      ? [{ label, text: String(value) }] : [])
}

function headline(text: string | undefined, fallback: string): string {
  return text?.trim().split("\n", 1)[0]?.slice(0, 140) || fallback
}

function toolInput(tool: Tool, payload: Record<string, unknown>) {
  if (tool === "python") return fields({ Code: payload.code })
  if (tool === "shell") return fields({ Command: payload.command, Directory: payload.cwd })
  return fields({ Server: payload.server, Tool: payload.tool, "Argument summary": payload.args_summary })
}

function finishTool(step: TraceStep, entry: TraceEntry, p: Record<string, unknown>) {
  step.endId = entry.id
  if (typeof p.duration_ms === "number") step.durationMs = p.duration_ms
  if (p.timed_out === true) step.status = "timeout"
  else if (p.cancelled === true || p.ok === false) step.status = "failed"
  else if (typeof p.exit_code === "number") step.status = p.exit_code === 0 ? "ok" : "failed"
  else step.status = p.ok === true ? "ok" : "incomplete"
  step.fields.push(...fields({
    "Exit code": p.exit_code, Stdout: p.stdout, Stderr: p.stderr, Value: p.value,
    "Subprocess output": p.subprocess_output, Error: p.error,
    Cancellation: p.cancelled === true ? "Cancelled" : undefined,
    Output: p.truncated === true ? "Recorded output was truncated." : undefined,
  }))
  if (p.truncated === true) step.truncated = true
}

function hostCall(id: number, p: Record<string, unknown>): HostCall {
  const num = (value: unknown) => typeof value === "number" ? value : undefined
  const str = (value: unknown) => typeof value === "string" && value.length > 0 ? value : undefined
  return {
    id, tool: String(p.tool ?? "unknown"), summary: str(p.summary), ok: p.ok === true,
    exitCode: num(p.exit_code), timedOut: p.timed_out === true || undefined, durationMs: num(p.duration_ms), error: str(p.error),
  }
}

/** A host call that did not do what the cell asked: an error, a timeout, or a failing command. */
export function hostCallFailed(call: HostCall) {
  return !call.ok || call.timedOut === true || (call.exitCode !== undefined && call.exitCode !== 0)
}

const skipReasons: Record<string, string> = {
  rejected: "Rejected", interrupted: "Interrupted", budget_exhausted: "Goal budget exhausted",
  invalid_arguments: "Invalid arguments", unknown_tool: "Unknown tool", error: "Execution error",
}

function stepsOnPath(path: TraceEntry[]): TraceStep[] {
  const steps: TraceStep[] = []
  const pending = new Map<string, TraceStep>()
  let turn: number | null = null
  // A direct !Python prompt opens the kernel without adding a model-history item.
  // A literal/scheduled ! prompt records its input before the model can call tools.
  let directPython = false
  for (const entry of path) {
    const { id, type, event = "", payload = {} } = entry
    const time = entry.ts_ms ?? null
    if (type === "turn" || type === "undo" || type === "redo" || type === "item") directPython = false
    if (type === "turn") turn = id
    if (type === "undo" || type === "redo") turn = null
    function add(kind: Kind, title: string, data: Field[]): TraceStep {
      const step: TraceStep = { id, turn, time, kind, title, fields: data }
      steps.push(step)
      return step
    }
    if (type === "turn") add("turn", entry.label || "Untitled turn", fields({ Label: entry.label }))
    if (type === "undo" || type === "redo") {
      add(type, type === "undo" ? "Conversation rewound" : "Conversation restored", fields({ Notice: entry.notice }))
    }
    if (type === "compaction") add("compaction", "Context compacted", fields({ Summary: entry.summary }))
    if (type !== "event") continue

    const toolEvent = Object.hasOwn(toolEvents, event) ? toolEvents[event] : undefined
    if (toolEvent) {
      const [tool, phase] = toolEvent
      const key = typeof payload.id === "string" ? `${tool}/${payload.id}` : null
      let step = phase === "end" && key ? pending.get(key) : undefined
      if (!step) {
        const data = toolInput(tool, payload)
        const title = tool === "mcp" ? [payload.server, payload.tool].filter(Boolean).join(" / ") : data[0]?.text
        step = add(tool, headline(title, { python: "Python execution", shell: "Shell command", mcp: "MCP call" }[tool]), data)
        if (directPython && (tool === "python" || tool === "mcp")) step.userInitiated = true
      }
      if (phase === "start") {
        step.status = "incomplete"
        if (key) pending.set(key, step)
      } else {
        finishTool(step, entry, payload)
        if (key) pending.delete(key)
      }
      continue
    }
    if (event === "host.call") {
      // Calls arrive while their cell runs, so the cell is still pending.
      const cell = typeof payload.exec_id === "string" ? pending.get(`python/${payload.exec_id}`) : undefined
      if (cell) (cell.hostCalls ??= []).push(hostCall(id, payload))
      continue
    }
    if (event === "tool.skipped") {
      const reason = String(payload.reason ?? "")
      const step = add("skipped", `Not executed · ${skipReasons[reason] ?? reason}`, fields({
        Reason: skipReasons[reason] ?? reason, Detail: payload.detail, Code: payload.code, Arguments: payload.arguments,
      }))
      step.status = "skipped"
      continue
    }
    if (event === "turn.outcome") {
      const marker = steps.find(step => step.kind === "turn" && step.id === turn)
      if (marker) {
        (marker.outcomes ??= []).push({
          outcome: String(payload.outcome ?? "unknown"),
          modelSteps: typeof payload.model_steps === "number" ? payload.model_steps : undefined,
          durationMs: typeof payload.duration_ms === "number" ? payload.duration_ms : undefined,
          goalSignal: typeof payload.goal_signal === "string" ? payload.goal_signal : undefined,
          budgetExhausted: typeof payload.budget_exhausted === "boolean" ? payload.budget_exhausted : undefined,
        })
      }
      continue
    }
    const text = typeof payload.text === "string" ? payload.text : undefined
    switch (event) {
      case "user.message":
        directPython = text?.trimStart().startsWith("!") === true
        add("user", headline(text, "User message"), fields({ Message: text }))
        break
      case "llm.text_done": add("assistant", headline(text, "Agent response"), fields({ Response: text })); break
      case "llm.reasoning_done": add("reasoning", headline(text, "Reasoning"), fields({ Reasoning: text })); break
      case "error": {
        const message = typeof payload.message === "string" ? payload.message : undefined
        add("error", headline(message, "Error"), fields({ Error: message })).status = "failed"
        break
      }
      case "system.notice": add("notice", headline(text, "System notice"), fields({ Notice: text })); break
      case "mode.changed": add("notice", "Permission mode changed", fields({ Mode: payload.mode })); break
      case "skill.loaded": add("notice", "Skill loaded", fields({ Skill: payload.name, Source: payload.source, Via: payload.via })); break
      case "ptc.kernel_started": add("notice", "Python kernel started", fields({ Sandbox: payload.sandbox, PID: payload.pid })); break
    }
  }
  // Calls are displayed at their start, but the agent can act on the result only after their end.
  // A later prompt or rewind starts a new context and cannot be the response to this step.
  const completed = new Map(steps.map(step => [step.endId ?? step.id, step]))
  const started = new Map(steps.map(step => [step.id, step]))
  let nextAction: number | undefined
  for (let i = path.length - 1; i >= 0; i--) {
    const id = path[i]!.id
    const done = completed.get(id)
    if (done && done.status !== "incomplete") done.nextActionId = nextAction
    const step = started.get(id)
    if (step && isAgentAction(step)) nextAction = id
    else if (step && ["user", "turn", "shell", "undo", "redo"].includes(step.kind)) nextAction = undefined
  }
  return steps
}

const contextLabels = new Map(Object.entries({
  user: "User-role messages", assistant: "Assistant messages", developer: "Developer messages",
  system: "System messages", function_call: "Tool calls", function_call_output: "Tool outputs",
  pylon_anthropic_content: "Provider content", reasoning: "Reasoning items",
}))

function emptyHistory(): History {
  return { items: 0, bytes: 0, contributors: new Map() }
}

function addHistoryItem(history: History, label: string, bytes?: number) {
  const group = history.contributors.get(label) ?? { label, items: 0, bytes: 0 }
  group.items++
  group.bytes = group.bytes !== null && bytes != null ? group.bytes + bytes : null
  history.contributors.set(label, group)
  history.items++
  history.bytes = history.bytes !== null && bytes != null ? history.bytes + bytes : null
}

/** Replay changes to the model's history on this branch. A summary replaces prior items,
 * while a rewind/redo contributes its developer notice on the selected ancestry. */
function analyzeContext(path: TraceEntry[], steps: TraceStep[]) {
  const byId = new Map(steps.map(step => [step.id, step]))
  let history = emptyHistory()
  let userIds: number[] = []
  let previous: TraceStep | undefined
  let compactions = 0
  let usageRows = 0
  let inputTokens: number | null = 0
  let outputTokens: number | null = 0

  for (const entry of path) {
    const step = byId.get(entry.id)
    if (entry.type === "usage") {
      usageRows++
      inputTokens = inputTokens !== null && entry.input_tokens != null ? inputTokens + entry.input_tokens : null
      outputTokens = outputTokens !== null && entry.output_tokens != null ? outputTokens + entry.output_tokens : null
    }
    if (entry.type === "item") {
      addHistoryItem(history, contextLabels.get(entry.context_kind ?? "") ?? "Other items", entry.context_bytes)
    } else if ((entry.type === "undo" || entry.type === "redo") && entry.notice != null) {
      addHistoryItem(history, "Developer messages", entry.context_bytes)
    }
    if (!step) continue
    if (step.kind === "compaction") {
      const beforeBytes = entry.before_bytes ?? history.bytes ?? undefined
      const afterBytes = entry.after_bytes ?? entry.context_bytes
      step.compaction = {
        trigger: entry.trigger, focus: entry.focus, beforeItems: entry.before_items ?? history.items,
        contributors: Array.from(history.contributors.values()).sort((a, b) => (b.bytes ?? -1) - (a.bytes ?? -1)),
        beforeBytes, afterBytes,
        sizeSource: entry.before_bytes != null && entry.after_bytes != null ? "recorded"
          : beforeBytes !== undefined || afterBytes !== undefined ? "reconstructed" : "unavailable",
        thresholdBytes: entry.threshold_bytes, inputTokens: entry.summary_input_tokens, outputTokens: entry.summary_output_tokens,
        previousId: previous?.id, sourceUserIds: userIds,
      }
      previous = step
      userIds = []
      compactions++
      history = emptyHistory()
      addHistoryItem(history, "Previous summary", afterBytes)
    } else {
      if (step.kind === "user") userIds.push(step.id)
      if (!previous?.compaction) continue
      step.contextCompactionId = previous.id
      if (previous.compaction.followingActionId === undefined && isAgentAction(step)) {
        previous.compaction.followingActionId = step.id
      }
    }
  }
  return {
    compactions, historyItems: history.items, historyBytes: history.bytes,
    usage: { inputTokens: usageRows ? inputTokens : null, outputTokens: usageRows ? outputTokens : null },
  }
}

function isAgentAction(step: TraceStep) {
  return !step.userInitiated &&
    (step.kind === "assistant" || step.kind === "reasoning" || step.kind === "python" || step.kind === "mcp" || step.kind === "skipped")
}

const toolStepKinds = new Set<Kind>(["python", "mcp", "skipped"])

/** The last line of an error, with numbers and paths masked, so retries of the same failure compare equal. */
function errorSignature(text: string | undefined) {
  const line = text?.trim().split("\n").filter(Boolean).at(-1)
  return line?.replace(/(?:\/[\w.@+-]+)+/g, "<path>").replace(/\d+/g, "N").slice(0, 200)
}

function stepFailure(step: TraceStep): string | undefined {
  if (step.kind === "skipped") return undefined
  if (step.status === "failed" || step.status === "timeout") {
    return errorSignature(step.fields.find(f => f.label === "Error" || f.label === "Stderr")?.text) ?? step.status
  }
  const failed = step.hostCalls?.find(hostCallFailed)
  if (failed) return `${failed.tool}: ${errorSignature(failed.error) ?? (failed.timedOut ? "timeout" : `exit ${failed.exitCode}`)}`
  return undefined
}

function normalizedCode(step: TraceStep) {
  return step.fields.find(f => f.label === "Code")?.text.replace(/\s+/g, " ").trim()
}

/** Flags steps that commonly mark an agent mistake. The rules only read what the
 * journal recorded; each problem points at the step to inspect first. */
export function findProblems(steps: TraceStep[]): Problem[] {
  const problems: Problem[] = []
  const flag = (rule: string, severity: Severity, step: TraceStep, title: string, detail?: string) =>
    problems.push({ rule, severity, stepId: step.id, title, detail })
  const turnSteps = new Map<number | null, TraceStep[]>()
  for (const step of steps) {
    const list = turnSteps.get(step.turn) ?? []
    list.push(step)
    turnSteps.set(step.turn, list)
  }

  for (const step of steps) {
    if (step.kind === "turn") {
      for (const result of step.outcomes ?? []) {
        if (result.outcome === "failed") flag("turn_failed", "high", step, "Turn ended in failure")
        if (result.budgetExhausted) flag("budget_exhausted", "medium", step, "Goal token budget ran out")
        if (result.goalSignal === "blocked") flag("goal_blocked", "medium", step, "Agent reported the goal as blocked")
      }
    }
    if (step.kind === "error") flag("error", "high", step, "Error", step.title)
    if (step.kind === "undo") flag("rewound", "medium", step, "User rewound the conversation", "The rewound turns are on the reverted branch.")
    if (step.kind === "notice" && step.title.startsWith("Interrupted by user")) flag("interrupted", "medium", step, "User interrupted the turn")
    if (step.kind === "notice" && step.title.startsWith("Auto mode blocked")) flag("reviewer_blocked", "medium", step, "Auto-mode reviewer blocked an action", step.title)
    if (step.kind === "skipped" && step.fields[0]?.text !== skipReasons.interrupted) {
      flag("not_executed", step.fields[0]?.text === skipReasons.rejected ? "medium" : "high", step, step.title,
        step.fields.find(f => f.label === "Detail")?.text)
    }
    if (step.kind === "python" && step.fields.some(f => f.label === "Error" && f.text.includes("Python kernel unavailable"))) {
      flag("kernel_crash", "high", step, "Python kernel crashed during the cell")
    }
    if (step.kind === "python" && step.status === "ok") {
      const failed = step.hostCalls?.filter(hostCallFailed) ?? []
      if (failed.length) {
        flag("hidden_failure", "high", step, `Cell finished OK but ${failed.length} SDK call${failed.length === 1 ? "" : "s"} failed`,
          failed.map(c => `${c.tool} ${c.summary ?? ""}`.trim()).join("\n"))
      }
    }
  }

  for (const [turn, list] of turnSteps) {
    if (turn === null) continue
    const signatures = new Map<string, number>()
    const failedCode = new Set<string>()
    let agentActed = false
    for (const [index, step] of list.entries()) {
      // A user message after the agent started acting is a correction (steering).
      if (step.kind === "user" && agentActed) flag("steered", "medium", step, "User corrected the agent mid-turn", step.title)
      if (isAgentAction(step)) agentActed = true

      const failure = stepFailure(step)
      const code = step.kind === "python" && !step.userInitiated ? normalizedCode(step) : undefined
      if (code && failedCode.has(code)) flag("same_retry", "medium", step, "Retried identical code after it failed")
      if (failure) {
        if (code) failedCode.add(code)
        const seen = (signatures.get(failure) ?? 0) + 1
        signatures.set(failure, seen)
        if (seen === 3) flag("repeated_failure", "medium", step, "Same failure three times in one turn", failure)
      }

      if (step.truncated && !list.slice(index + 1).some(s => s.fields.some(f => f.label === "Code" && f.text.includes("_last_overflow_output")))) {
        flag("truncated_unread", "low", step, "Output was truncated and the rest was never read")
      }

      // Answering right after a failure (reasoning aside), with no further tool use in the turn.
      if (failure || (step.kind === "skipped" && step.fields[0]?.text !== skipReasons.interrupted)) {
        const rest = list.slice(index + 1)
        const next = rest.findIndex(s => isAgentAction(s) && s.kind !== "reasoning")
        if (next >= 0 && rest[next]!.kind === "assistant" && !rest.slice(next + 1).some(s => toolStepKinds.has(s.kind))) {
          flag("ended_after_failure", "high", rest[next]!, "Agent answered right after a failed action", failure ?? step.title)
        }
      }
    }
  }
  const order = { high: 0, medium: 1, low: 2 }
  return problems.sort((a, b) => order[a.severity] - order[b.severity] || a.stepId - b.stepId)
}

/** Select the branch before pairing calls. A result on another branch cannot complete a call here. */
export function buildTrace(entries: TraceEntry[], requestedLeaf?: number) {
  const byId = new Map(entries.map(entry => [entry.id, entry]))
  const parents = new Set(entries.map(entry => entry.parent_id))
  const currentLeaf = entries.at(-1)?.id ?? null
  const selectedLeaf = requestedLeaf ?? currentLeaf
  const branches = entries.filter(entry => !parents.has(entry.id)).reverse()
    .map(entry => ({ leaf: entry.id, current: entry.id === currentLeaf }))
  if (requestedLeaf !== undefined && !branches.some(branch => branch.leaf === requestedLeaf)) {
    throw new RangeError("This branch is no longer a leaf. Reload the current trace.")
  }
  const path: TraceEntry[] = []
  let id = selectedLeaf
  while (id !== null) {
    const entry = byId.get(id)
    if (!entry || path.length === entries.length) throw new Error("Incomplete journal ancestry")
    path.push(entry)
    id = entry.parent_id
  }
  path.reverse()
  const steps = stepsOnPath(path)
  const context = analyzeContext(path, steps)
  return { currentLeaf, selectedLeaf, branches, steps, context, problems: findProblems(steps) }
}
