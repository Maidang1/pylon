export type Agent = "pylon" | "codex"
export type Event = { type: string; payload?: Record<string, any>; [key: string]: any }

function number(value: unknown) {
  return typeof value === "number" && Number.isFinite(value) ? value : null
}

// Count terminal Codex items once. File changes expose paths, not the original
// patch, so they count as tools but cannot establish that a call was repeated.
export class Metrics {
  model: string | null = null
  outcome: string | null = null
  final = ""
  error: string | null = null
  inputTokens: number | null = null
  outputTokens: number | null = null
  cacheReadTokens: number | null = null
  costUsd: number | null = null
  modelSteps: number | null = null
  tools: Record<string, number> = {}
  hostTools: Record<string, number> = {}
  comparable = 0
  repeats = 0
  private seen = new Set<string>()
  private started = false

  private call(name: string, args?: string) {
    this.tools[name] = (this.tools[name] ?? 0) + 1
    if (!args) return
    this.comparable++
    const key = name + "\n" + args
    if (this.seen.has(key)) this.repeats++
    this.seen.add(key)
  }

  observe(event: Event) {
    const p = event.payload ?? {}
    const item = event.item
    switch (event.type) {
      case "session.snapshot":
        this.model = p.model ?? null
        break
      case "user.message":
      case "turn.started":
        this.started = true
        break
      case "llm.usage":
        this.final = ""
        // Pylon emits cumulative values and defaults missing token counts to 0.
        if (p.total_input_tokens || p.total_output_tokens) {
          this.inputTokens = number(p.total_input_tokens)
          this.outputTokens = number(p.total_output_tokens)
        }
        if (p.cache_reported) this.cacheReadTokens = number(p.total_cache_read_tokens)
        break
      case "llm.text_done":
        this.final = p.text ?? ""
        break
      case "ptc.exec_start":
        this.call("python_repl", p.code)
        break
      case "host.call":
        if (p.tool) this.hostTools[p.tool] = (this.hostTools[p.tool] ?? 0) + 1
        break
      case "turn.outcome":
        this.modelSteps = number(p.model_steps)
        this.costUsd = number(p.cost_usd)
        break
      case "turn.finished":
        this.outcome = p.outcome
        break
      case "item.completed":
        if (item.type === "agent_message") this.final = item.text
        else if (item.type === "command_execution") this.call(item.type, item.command)
        else if (item.type === "mcp_tool_call") this.call(item.type, item.arguments && JSON.stringify([item.server, item.tool, item.arguments]))
        else if (item.type === "web_search") this.call(item.type, item.query)
        else if (["file_change", "collab_tool_call", "dynamic_tool_call"].includes(item.type)) this.call(item.type)
        break
      case "turn.completed":
        this.outcome = "completed"
        this.inputTokens = number(event.usage?.input_tokens)
        this.outputTokens = number(event.usage?.output_tokens)
        this.cacheReadTokens = number(event.usage?.cached_input_tokens)
        this.costUsd = number(event.usage?.cost_usd ?? event.cost_usd)
        break
      case "turn.failed":
        this.outcome = "failed"
        this.error = event.error?.message ?? "turn.failed"
        break
      case "error":
        this.error = p.message ?? event.message ?? "agent error"
        break
    }
  }

  report() {
    const total = Object.values(this.tools).reduce((sum, n) => sum + n, 0)
    const claim = this.final.trim().match(/(?:^|\n)RESULT: (DONE|BLOCKED)$/)?.[1] ?? null
    return {
      model: this.model, outcome: this.outcome, claim, final: this.final.slice(-1500),
      inputTokens: this.inputTokens, outputTokens: this.outputTokens, cacheReadTokens: this.cacheReadTokens,
      costUsd: this.costUsd, modelSteps: this.modelSteps,
      toolCalls: this.started || total ? total : null, tools: this.tools, hostTools: this.hostTools,
      comparableCalls: this.comparable, repeatedCalls: this.comparable ? this.repeats : null,
    }
  }
}
