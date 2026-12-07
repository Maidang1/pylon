import { expect, test } from "bun:test"
import { runTaskCommand } from "../src/client/task-commands"

test("budget and heartbeat CLI forms map to the durable task protocol", () => {
  const sent: unknown[] = []
  const client = { send(type: string, payload?: unknown) { sent.push([type, payload]) } }
  runTaskCommand(client, "/goal", "--turns 3 --seconds 120 写一个例子")
  runTaskCommand(client, "/heartbeat", "5m 检查进度")
  runTaskCommand(client, "/schedule", "cron 30 9 * * MON-FRI 检查昨天的结果")
  runTaskCommand(client, "/schedule", "pause daily")
  runTaskCommand(client, "/schedule", "resume daily")
  runTaskCommand(client, "/goal", "check --gate-timeout help --gate printf '%s' pass")
  expect(sent).toEqual([
    ["goal.set", { objective: "写一个例子", max_turns: 3, max_seconds: 120 }],
    ["schedule.add", { every_seconds: 300, prompt: "检查进度" }],
    ["schedule.add", { cron: "30 9 * * MON-FRI", prompt: "检查昨天的结果" }],
    ["schedule.pause", { id: "daily" }],
    ["schedule.resume", { id: "daily" }],
    ["goal.set", { objective: "check --gate-timeout help", gate: "printf '%s' pass" }],
  ])
  expect(() => runTaskCommand(client, "/goal", "--tokens 0 test")).toThrow()
})

test("/loop recognizes leading intervals first, then trailing every clauses, and preserves other prompts", () => {
  const sent: unknown[] = []
  const client = { send(type: string, payload?: unknown) { sent.push([type, payload]) } }
  for (const input of ["5m check every 2 hours", "check CI every 2 hours", "check CI every 30s", "check every PR", "5m", "", "status"]) {
    runTaskCommand(client, "/loop", input)
  }
  expect(sent).toEqual([
    ["loop.add", { every_seconds: 300, prompt: "check every 2 hours" }],
    ["loop.add", { every_seconds: 7200, prompt: "check CI" }],
    ["loop.add", { every_seconds: 30, prompt: "check CI" }],
    ["loop.add", { prompt: "check every PR" }],
    ["loop.add", { every_seconds: 300, prompt: "" }],
    ["loop.add", { prompt: "" }],
    ["loop.add", { prompt: "status" }],
  ])
  expect(() => runTaskCommand(client, "/loop", "0m test")).toThrow("positive")
})
