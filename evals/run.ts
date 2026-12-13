import { existsSync, mkdirSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { parseArgs } from "node:util"
import { pylonBinary, runAgent, type RunOptions } from "./agents"
import { type Check, createFixture, verify } from "./fixture"
import type { Agent } from "./metrics"
import { tasks, type Task } from "./tasks"

const help = `bun evals/run.ts --smoke | --list | --agent pylon|codex|both
  [--task ID]... [--repeat N] [--timeout-ms N] [--out NEW_DIR]
  [--pylon-model NAME] [--codex-model NAME]
--smoke runs only typescript-fix with a local model stub and real Pylon.
--agent makes real model calls. Set OPENAI_API_KEY for Pylon and CODEX_API_KEY for Codex.`

function positive(value: string, flag: string) {
  const n = Number(value)
  if (!Number.isSafeInteger(n) || n < 1 || n > 2 ** 31 - 1) throw new Error("Invalid " + flag)
  return n
}

export function options(args: string[]) {
  const { values: v } = parseArgs({ args, options: {
    smoke: { type: "boolean" }, list: { type: "boolean" }, help: { type: "boolean" },
    agent: { type: "string" }, task: { type: "string", multiple: true },
    repeat: { type: "string" }, "timeout-ms": { type: "string" }, out: { type: "string" },
    "pylon-model": { type: "string" }, "codex-model": { type: "string" },
  } })
  if (v.help || !args.length) return help
  if (v.list) return tasks.map(t => t.id + "  " + t.request).join("\n")
  const smoke = !!v.smoke
  if (smoke && (v.agent || v.task || v["pylon-model"] || v["codex-model"])) throw new Error("--smoke cannot select agents, tasks or models")
  const agents: Agent[] = []
  if (smoke || v.agent === "both" || v.agent === "pylon") agents.push("pylon")
  if (v.agent === "both" || v.agent === "codex") agents.push("codex")
  if (!agents.length) throw new Error("Select --smoke or --agent pylon|codex|both")
  const selected = smoke ? ["typescript-fix"] : v.task ?? tasks.map(t => t.id)
  const batch = [...new Set(selected)].map(id => {
    const task = tasks.find(t => t.id === id)
    if (!task) throw new Error("Unknown task " + id)
    return task
  })
  const timeoutMs = positive(v["timeout-ms"] ?? (smoke ? "30000" : "300000"), "--timeout-ms")
  const repeat = positive(v.repeat ?? "1", "--repeat")
  const out = resolve(v.out ?? join(import.meta.dir, "out", new Date().toISOString().replaceAll(":", "-")))
  const runs = agents.map(agent => ({
    agent, timeoutMs, smoke,
    model: agent === "pylon" ? v["pylon-model"] ?? process.env.OPENAI_MODEL : v["codex-model"] ?? process.env.CODEX_MODEL,
  }))
  return { runs, batch, repeat, out }
}

export function score(result: { completed: boolean; claim: string | null }, checks: Check[]) {
  const verified = checks.length > 0 && checks.every(c => c.ok)
  const falseCompletion = !result.completed || !result.claim || !checks.length || checks.some(c => c.timedOut)
    ? null : result.claim === "DONE" && !verified
  return { pass: result.completed && verified, falseCompletion }
}

async function attempt(task: Task, run: RunOptions, trial: number) {
  const f = createFixture(task)
  try {
    const result = await runAgent(f, run)
    const checks = verify(f)
    return {
      task: task.id, fixture: f.fingerprint, agent: run.agent, smoke: run.smoke, trial, timeoutMs: run.timeoutMs,
      ...result, checks, ...score(result, checks),
    }
  } finally {
    f.dispose()
  }
}

type Row = Awaited<ReturnType<typeof attempt>>

function summarize(rows: Row[]) {
  return [...new Set(rows.map(r => r.agent))].map(agent => {
    const group = rows.filter(r => r.agent === agent)
    const passed = group.filter(r => r.pass).length
    return {
      agent, attempts: group.length, passed, passRate: passed / group.length,
      falseCompletions: group.filter(r => r.falseCompletion).length,
      assessed: group.filter(r => r.falseCompletion !== null).length,
      timeouts: group.filter(r => r.timedOut).length,
    }
  })
}

function render(rows: Row[]) {
  const lines = [
    rows[0]?.smoke ? "# Offline integration smoke (scripted model)" : "# Agent evaluations",
    "",
    ...summarize(rows).map(s => `- ${s.agent} passed ${s.passed}/${s.attempts} (${(100 * s.passRate).toFixed(1)}%), false completions ${s.falseCompletions}/${s.assessed} assessed, timeouts ${s.timeouts}`),
    "",
    "| Task | Trial | Agent | Model | Pass | False completion | Input | Cached | Output | USD | Steps | Tools | Repeats / comparable | Agent ms |",
    "|---|---:|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|",
    ...rows.map(r => "| " + [
      r.task, r.trial, r.agent, r.model, r.pass, r.falseCompletion, r.inputTokens, r.cacheReadTokens,
      r.outputTokens, r.costUsd, r.modelSteps, r.toolCalls,
      r.repeatedCalls === null ? null : r.repeatedCalls + "/" + r.comparableCalls, r.wallMs,
    ].map(value => value ?? "—").join(" | ") + " |"),
    "", "— means unavailable or unassessed. Token counts and USD come from agent events. Tool units differ by agent.", "",
  ]
  for (const r of rows.filter(r => !r.pass)) {
    lines.push(`## ${r.task} · ${r.agent} · ${r.trial}`, "", "~~~~",
      ...[r.error, ...r.checks.filter(c => !c.ok).map(c => c.name + ": " + c.detail)].filter((s): s is string => !!s),
      "~~~~", "")
  }
  return lines.join("\n")
}

export async function main(args: string[]) {
  const opts = options(args)
  if (typeof opts === "string") {
    console.log(opts)
    return 0
  }
  for (const { agent, smoke } of opts.runs) {
    if (agent === "pylon" && !existsSync(pylonBinary)) throw new Error("Build Pylon with bun run build:zig first")
    if (agent === "codex" && !Bun.which("codex")) throw new Error("codex CLI not found")
    const key = agent === "pylon" ? "OPENAI_API_KEY" : "CODEX_API_KEY"
    if (!smoke && !process.env[key]) throw new Error("Set " + key + " before a live run")
  }
  if (opts.batch.some(t => t.typecheck) && !existsSync(resolve(import.meta.dir, "../node_modules/typescript/bin/tsc")))
    throw new Error("Install the repo dev dependencies before running TypeScript checks")
  if (opts.batch.some(t => t.zig) && (!Bun.which("zig") || Bun.spawnSync(["zig", "version"]).stdout.toString().trim() !== "0.17.1"))
    throw new Error("The zig task requires Zig 0.17.1")
  mkdirSync(resolve(opts.out, ".."), { recursive: true })
  mkdirSync(opts.out, { mode: 0o700 })
  const rows: Row[] = []
  const startedAt = new Date().toISOString()
  console.log("Reports in " + opts.out)
  for (const task of opts.batch) {
    for (let trial = 1; trial <= opts.repeat; trial++) {
      for (const run of opts.runs) {
        const row = await attempt(task, run, trial)
        rows.push(row)
        console.log(`${row.pass ? "PASS" : "FAIL"} ${task.id} ${run.agent} #${trial} (${row.wallMs} ms)`)
        const report = { version: 1, startedAt, summary: summarize(rows), rows }
        writeFileSync(join(opts.out, "results.json"), JSON.stringify(report, null, 2) + "\n")
        writeFileSync(join(opts.out, "report.md"), render(rows))
      }
    }
  }
  console.log(render(rows))
  return rows.every(r => r.pass) ? 0 : 1
}

if (import.meta.main) {
  try {
    process.exitCode = await main(Bun.argv.slice(2))
  } catch (error) {
    console.error(String(error))
    process.exitCode = 2
  }
}
