import { DaemonClient } from "./daemon-client"
import { sessionSnapshot } from "./session-cli"
import type { LongTasksState } from "./long-tasks"
import { describeTasks, runTaskCommand } from "./task-commands"

export const TASK_HELP = `  pylon-agent --goal OBJECTIVE [--goal-token-budget N]   Start a new goal and open its TUI
  pylon-agent goal ID [status|pause|resume|complete|clear|[budget] objective]
  pylon-agent schedule list ID
  pylon-agent schedule add ID <in|at|every> TIME [--] PROMPT
  pylon-agent schedule add ID cron "MIN HOUR DAY MONTH WEEKDAY" [--] PROMPT (UTC)
  pylon-agent schedule pause|resume|cancel ID JOB_ID`

export async function startGoal(argv: string[]): Promise<{ sessionId: string }> {
  const [objective, flag, tokens, ...extra] = argv
  if (!objective?.trim() || extra.length || (flag !== undefined && (flag !== "--goal-token-budget" || !tokens))) {
    throw new Error("Usage: pylon-agent --goal OBJECTIVE [--goal-token-budget N]")
  }
  const maxTokens = tokens === undefined ? undefined : Number(tokens)
  if (maxTokens !== undefined && (!Number.isSafeInteger(maxTokens) || maxTokens < 1)) throw new Error("Token budget must be a positive integer.")
  const client = new DaemonClient()
  try {
    await client.connect()
    const { payload } = await sessionSnapshot(client)
    const done = client.waitForEvent(e => (e.type === "error" && e.seq === 0) ||
      (e.type === "long_tasks.state" && e.seq > 0 && e.payload.goal?.objective === objective))
    client.send("goal.set", { objective, max_tokens: maxTokens })
    const result = await done
    if (result.type === "error") throw new Error(String(result.payload.message))
    return { sessionId: payload.session_id }
  } finally { client.close() }
}

export async function taskCli(argv: string[]): Promise<void> {
  let [group, ...args] = argv
  let json = args[0] === "--json"
  if (json) args = args.slice(1)
  // Flags after a status/list operation are unambiguous, unlike words in a goal or shell gate.
  if (args.at(-1) === "--json" && (group === "schedule" && args[0] === "list" || group === "goal" && (args.length === 2 || args[1] === "status"))) {
    args.pop()
    json = true
  }
  if (args.includes("--help")) { console.log(TASK_HELP); return }
  let action = ""
  if (group === "schedule") action = args.shift() ?? ""
  const session = args.shift()
  if (!session) throw new Error(TASK_HELP)
  if (group === "schedule") {
    if (action === "list" && !args.length) args = ["list"]
    else if (["pause", "resume", "cancel"].includes(action) && args.length === 1) args.unshift(action)
    else if (action === "add" && ["in", "every", "at", "cron"].includes(args[0] ?? "") && args.length >= 3) {
      if (args[2] === "--") args.splice(2, 1)
    } else throw new Error(TASK_HELP)
  }
  const text = args.join(" ")
  const client = new DaemonClient()
  try {
    await client.connect()
    await sessionSnapshot(client, session)
    // Parse before subscribing so malformed arguments leave no outstanding waiter.
    let frame: { type: string; payload?: Record<string, unknown> } | undefined
    runTaskCommand({ send(type, payload) { frame = { type, payload } } }, "/" + group, text)
    if (!frame) throw new Error("Missing task command")
    const read = frame.type === "long_tasks.get"
    const done = client.waitForEvent(e => (e.type === "error" && e.seq === 0) ||
      (e.type === "long_tasks.state" && (read || e.seq > 0)))
    client.send(frame.type, frame.payload)
    const reply = await done
    if (reply.type === "error") throw new Error(String(reply.payload.message))
    console.log(json ? JSON.stringify(reply.payload) : describeTasks(reply.payload as LongTasksState))
  } finally { client.close() }
}
