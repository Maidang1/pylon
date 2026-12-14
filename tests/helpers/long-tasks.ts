// Test-only daemon protocol support; not part of the installed runtime.
import type { DaemonClient } from "./daemon-client"

export interface GoalBudget {
  max_turns?: number
  max_tokens?: number
  max_seconds?: number
  gate?: string | null
  max_gate?: number
  gate_timeout_seconds?: number
}

export interface Goal extends Required<GoalBudget> {
  gate_attempts: number
  last_gate: {
    status: "passed" | "failed" | "timed_out" | "cancelled" | "error"
    exit_code: number | null
    cwd: string
    sandbox: string
    duration_ms: number
    stdout: string
    stderr: string
    truncated: boolean
  } | null
  objective: string
  status: "active" | "paused" | "completed" | "exhausted" | "failed"
  reason: string
  turns_used: number
  tokens_used: number
  started_at_ms: number
}

export interface Schedule {
  delivery_mode?: "steer" | "follow_up" | null
  id: string
  prompt: string
  /** Minute, hour, day of month, month and day of week in UTC. */
  cron: string | null
  timezone: "UTC"
  loop_expires_at_ms?: number | null
  at_ms: number | null
  every_seconds: number | null
  next_at_ms: number | null
  status: "scheduled" | "running" | "completed" | "paused" | "failed"
  reason: string
}

export interface LongTasksState {
  goal: Goal | null
  schedules: Schedule[]
}

export function longTasks(client: Pick<DaemonClient, "send">) {
  return {
    get: () => client.send("long_tasks.get"),
    setGoal: (objective: string, budget: GoalBudget = {}) => client.send("goal.set", { objective, ...budget }),
    resumeGoal: (budget: GoalBudget = {}) => client.send("goal.resume", { ...budget }),
    pauseGoal: () => client.send("goal.pause"),
    completeGoal: () => client.send("goal.complete"),
    clearGoal: () => client.send("goal.clear"),
    loop: (prompt: string, every_seconds?: number) => client.send("loop.add", { prompt, every_seconds }),
    every: (every_seconds: number, prompt: string) => client.send("schedule.add", { prompt, every_seconds }),
    at: (at_ms: number, prompt: string) => client.send("schedule.add", { prompt, at_ms }),
    cron: (cron: string, prompt: string) => client.send("schedule.add", { cron, prompt }),
    pauseSchedule: (id: string) => client.send("schedule.pause", { id }),
    resumeSchedule: (id: string) => client.send("schedule.resume", { id }),
    remove: (id: string) => client.send("schedule.remove", { id }),
  }
}
