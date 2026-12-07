import { homedir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { createInterface } from "node:readline/promises"
import { parseArgs } from "node:util"
import { ensureEmbeddedRuntime } from "./embedded-runtime"
import { runHeadlessTurn } from "./headless-cli"
import type { DaemonEnvelope } from "./protocol"

export const FACTORY_HELP = `  pylon-agent factory validate PATH [--params JSON] [--json]   Check a local machine.toml offline
  pylon-agent factory run PATH [--params JSON] [--json]        Run a local agent workflow in a new session`

interface Plan {
  name: string
  dependencies: Record<string, string[]>
  required_params: string[]
  limits: Record<string, number | null>
}

interface Report {
  name: string
  status: string
  reason: string | null
  states: Record<string, {status: string, id?: string, result?: string, error?: string}>
}

async function validate(request: string): Promise<Plan> {
  const runtime = await ensureEmbeddedRuntime(process.env.PYLON_HOME ?? join(homedir(), ".pylon"))
  const script = runtime ? join(dirname(runtime.pythonScript), "factory_validate.py")
    : resolve(import.meta.dir, "../../python/ptc_worker/factory_validate.py")
  const proc = Bun.spawn(["python3", "-I", "-S", script], {
    stdin: new Blob([request]), stdout: "pipe", stderr: "pipe",
  })
  const [code, stdout, stderr] = await Promise.all([
    proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text(),
  ])
  if (code !== 0) throw new Error(stderr.trim() || `Factory validator exited with code ${code}`)
  return JSON.parse(stdout)
}

async function approve(payload: DaemonEnvelope["payload"], signal: AbortSignal): Promise<boolean> {
  const terminal = createInterface({ input: process.stdin, output: process.stderr })
  const closed = new AbortController()
  terminal.once("close", () => closed.abort())
  terminal.once("SIGINT", () => process.emit("SIGINT"))
  try {
    console.error(JSON.stringify(payload, null, 2))
    const answer = await terminal.question("Allow this action once? [y/N] ", {
      signal: AbortSignal.any([signal, closed.signal]),
    })
    return /^(y|yes)$/i.test(answer.trim())
  } finally {
    terminal.close()
  }
}

export async function factoryCommand(args: string[]): Promise<number> {
  const { values, positionals } = parseArgs({
    args, allowPositionals: true, options: {
      params: { type: "string" }, json: { type: "boolean" }, help: { type: "boolean", short: "h" },
    },
  })
  if (values.help) {
    console.log(FACTORY_HELP)
    return 0
  }
  const [command, path] = positionals
  if (positionals.length !== 2 || !path || (command !== "validate" && command !== "run")) {
    throw new Error(FACTORY_HELP)
  }
  const params: unknown = values.params === undefined ? undefined : JSON.parse(values.params)
  if (params !== undefined && (params === null || typeof params !== "object" || Array.isArray(params))) {
    throw new Error("--params expects a JSON object")
  }
  // Preserve the original JSON number tokens for the Python validator.
  const paramField = values.params === undefined ? "" : `,"params":${values.params}`
  const request = `{"path":${JSON.stringify(resolve(path))}${paramField}}`
  if (command === "validate") {
    const plan = await validate(request)
    if (values.json) console.log(JSON.stringify(plan))
    else {
      console.log(`Valid machine: ${plan.name}`)
      for (const [state, deps] of Object.entries(plan.dependencies)) {
        console.log(`  ${state}  ${deps.length ? "after " + deps.join(", ") : "(entry)"}`)
      }
      if (plan.required_params.length) console.log("Required parameters:", plan.required_params.join(", "))
      console.log("Limits:", JSON.stringify(plan.limits))
    }
    return 0
  }

  // Only a fixed SDK call is executable. Machine paths and parameters travel as data.
  const encoded = Buffer.from(request).toString("base64")
  const prompt = `!await rlm.factory._run_cli(__import__('json').loads(__import__('base64').b64decode('${encoded}')))`
  let sessionId: string | undefined
  let report: Report | undefined
  const code = await runHeadlessTurn(prompt, {
    factory: true,
    onSession(id) { sessionId = id; console.error(`Factory session: ${id}`) },
    onEvent(ev) { if (ev.type === "factory.report") report = ev.payload as Report },
    onApproval: process.stdin.isTTY && process.stderr.isTTY ? approve : undefined,
  })
  if (code !== 0) return code
  if (!report) throw new Error("Factory finished without a report")
  if (values.json) console.log(JSON.stringify({ ...report, session_id: sessionId }))
  else {
    console.log(`${report.name}: ${report.status}${report.reason ? " (" + report.reason + ")" : ""}`)
    for (const [state, row] of Object.entries(report.states)) {
      console.log(`  ${state}  ${row.status}${row.id ? "  " + row.id : ""}`)
      if (row.error || row.result) console.log(row.error || row.result)
    }
  }
  return report.status === "done" ? 0 : 1
}
