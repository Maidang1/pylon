import type { DaemonClient } from "./daemon-client"
import { longTasks, type GoalBudget, type LongTasksState } from "./long-tasks"

export const TASK_COMMANDS = [
  { cmd: "/goal", takesArgs: true, desc: "Set an objective, inspect progress, pause, resume, complete or clear" },
  { cmd: "/autonomous", takesArgs: true, desc: "Run a goal with --turns N, --tokens N or --seconds N" },
  { cmd: "/loop", takesArgs: true, desc: "Repeat a prompt: /loop [5m] [prompt]. Omit the interval for model-paced checks" },
  { cmd: "/schedule", takesArgs: true, desc: "Schedule in/every/at or five-field cron (UTC), pause/resume/remove ID" },
  { cmd: "/heartbeat", takesArgs: true, desc: "Repeat a prompt: /heartbeat 10m check progress" },
]

export function describeTasks({ goal, schedules }: LongTasksState): string {
  const lines = [goal
    ? `Goal (${goal.status}) ${goal.objective}\n${goal.turns_used}/${goal.max_turns} turns · ${goal.tokens_used}/${goal.max_tokens} tokens · ${goal.max_seconds}s budget${goal.reason ? " · " + goal.reason : ""}`
    : "No goal set."]
  if (goal?.gate) {
    const result = goal.last_gate
    lines.push(`Gate (${goal.gate_attempts}/${goal.max_gate}): ${goal.gate}` +
      (result ? `\n${result.status} · exit ${result.exit_code ?? "—"} · ${result.cwd} · ${result.sandbox}\n${result.stdout}${result.stderr}${result.truncated ? "\n[truncated]" : ""}` : ""))
  }
  for (const job of schedules) {
    const next = job.next_at_ms ? new Date(job.next_at_ms).toLocaleString() : "—"
    const cadence = job.cron ? job.cron + " UTC" : job.every_seconds ? "every " + job.every_seconds + "s" : job.loop_expires_at_ms ? "self-paced" : "once"
    lines.push(`${job.id} · ${job.status} · ${cadence} · ${next}\n${job.prompt || "Default loop instructions"}${job.reason ? "\n" + job.reason : ""}`)
  }
  if (!schedules.length) lines.push("No scheduled prompts.")
  return lines.join("\n\n")
}

const budgetFields = { turns: "max_turns", tokens: "max_tokens", seconds: "max_seconds", "max-gate": "max_gate", "gate-timeout": "gate_timeout_seconds" } as const

function parseBudget(input: string) {
  const budget: GoalBudget = {}
  let rest = input
  while (rest.startsWith("--") && !rest.startsWith("--gate ")) {
    // The command is last, after a literal delimiter, so its shell quoting stays intact.
    const match = /^--(turns|tokens|seconds|max-gate|gate-timeout)\s+(\d+)(?:\s+|$)/.exec(rest)
    if (!match) throw new Error("Expected --turns N, --tokens N or --seconds N before the objective.")
    const value = Number(match[2])
    if (!Number.isSafeInteger(value) || value < 1) throw new Error("Budget must be a positive integer.")
    budget[budgetFields[match[1] as keyof typeof budgetFields]] = value
    rest = rest.slice(match[0].length)
  }
  const gate = /(?:^|\s)--gate\s+([\s\S]+)$/.exec(rest)
  if (gate) {
    rest = rest.slice(0, gate.index).trim()
    budget.gate = gate[1]!.trim()
  }
  return { budget, rest }
}

function duration(raw: string) {
  const m = /^(\d+)(s|m|h|d)?$/.exec(raw)
  if (!m) throw new Error("Expected a duration such as 30s, 10m, 2h or 1d.")
  const value = Number(m[1]) * ({ s: 1, m: 60, h: 3600, d: 86400 }[m[2] ?? "s"] ?? 1)
  if (!Number.isSafeInteger(value) || value < 1) throw new Error("Duration must be positive.")
  return value
}

export function runTaskCommand(client: Pick<DaemonClient, "send">, cmd: string, args: string) {
  const tasks = longTasks(client)
  if (cmd === "/loop") {
    const input = args.trim()
    const leading = /^(\d+[smhd])(?:\s+|$)/.exec(input)
    if (leading) return tasks.loop(input.slice(leading[0].length), duration(leading[1]!))
    const trailing = /(?:^|\s+)every\s+(\d+)\s*(seconds?|minutes?|hours?|days?|[smhd])$/i.exec(input)
    if (trailing) {
      const interval = trailing[1]! + trailing[2]![0]!.toLowerCase()
      return tasks.loop(input.slice(0, trailing.index), duration(interval))
    }
    return tasks.loop(input)
  }
  if (!args || args === "status" || args === "list") return tasks.get()
  if (cmd === "/goal" || cmd === "/autonomous") {
    if (args === "pause" || (cmd === "/autonomous" && args === "off")) return tasks.pauseGoal()
    if (args === "complete") return tasks.completeGoal()
    if (args === "clear") return tasks.clearGoal()
    if (/^resume(?:\s|$)/.test(args)) {
      const { budget, rest } = parseBudget(args.slice(6).trim())
      if (rest) throw new Error("Use /goal resume [--turns N --tokens N --seconds N].")
      return tasks.resumeGoal(budget)
    }
    const { budget, rest } = parseBudget(args)
    if (!rest) throw new Error("Provide a goal objective after the budget.")
    return tasks.setGoal(rest, budget)
  }
  const control = /^(pause|resume)\s+(\S+)$/.exec(args)
  if (control) return control[1] === "pause" ? tasks.pauseSchedule(control[2]!) : tasks.resumeSchedule(control[2]!)
  if (cmd === "/schedule" && args.startsWith("cron ")) {
    const fields = /^cron\s+(\S+\s+\S+\s+\S+\s+\S+\s+\S+)\s+([\s\S]+)$/.exec(args)
    if (!fields) throw new Error("Use /schedule cron MIN HOUR DAY MONTH WEEKDAY <prompt> (UTC).")
    return tasks.cron(fields[1]!, fields[2]!)
  }
  const remove = /^(?:remove|cancel|stop)\s+(\S+)$/.exec(args)
  if (remove) return tasks.remove(remove[1]!)
  const spec = cmd === "/heartbeat" && !args.startsWith("every ") ? "every " + args : args
  const match = /^(every|in|at)\s+(\S+)\s+([\s\S]+)$/.exec(spec)
  if (!match) throw new Error("Use /schedule in 5m <prompt>, every 1h <prompt>, at <ISO time> <prompt>, or remove <id>.")
  const [, action, when, prompt] = match
  if (action === "every") return tasks.every(duration(when!), prompt!)
  const at = action === "at" ? Date.parse(when!) : Date.now() + duration(when!) * 1000
  if (!Number.isSafeInteger(at) || at <= Date.now()) throw new Error("Scheduled time must be in the future.")
  return tasks.at(at, prompt!)
}
