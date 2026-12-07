import { parseArgs } from "node:util"
import { DaemonClient } from "../client/daemon-client"
import type { SessionInfo } from "../client/protocol"
import { buildTrace, type Problem, type TraceEntry } from "./history"
import viewer from "./viewer.html"

class QueryError extends Error {
  constructor(message: string, readonly status: number) { super(message) }
}

// Each HTTP request gets an unattached connection so overlapping reads cannot consume one another's replies.
async function query<T>(command: string, payload: Record<string, unknown>, reply: string): Promise<T> {
  const client = new DaemonClient({ restartStale: false })
  try {
    await client.connect()
    if (!client.supportsSessionTrace) {
      throw new QueryError("This daemon predates trace viewing. After active work finishes, run pylon-agent daemon restart.", 503)
    }
    const pending = client.waitForEvent<T>(event => event.seq === 0 && (event.type === reply || event.type === "error"), 30_000)
    client.send(command, payload)
    const event = await pending
    if (event.type === "error") {
      const message = String((event.payload as { message: string }).message)
      throw new QueryError(message, message.includes("Unknown session") ? 404 : 502)
    }
    return event.payload
  } finally {
    client.close()
  }
}

function json(data: unknown, status = 200) {
  return Response.json(data, { status, headers: { "Cache-Control": "no-store" } })
}

export function startTraceViewer() {
  return Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    development: false,
    routes: { "/": viewer },
    async fetch(req, server) {
      // Browsers may reach loopback through a rebinding hostname. Only the printed origin may read history.
      if (req.headers.get("host") !== server.url.host) return json({ error: "Unknown host" }, 403)
      if (req.method !== "GET") return json({ error: "Expected GET" }, 405)
      const url = new URL(req.url)
      try {
        if (url.pathname === "/api/sessions") {
          const result = await query<{ sessions: SessionInfo[] }>("session.list", { scope: "workspace" }, "session.list_result")
          return json(result.sessions)
        }
        const match = /^\/api\/sessions\/([a-zA-Z0-9_-]{1,64})$/.exec(url.pathname)
        if (!match) return json({ error: "Not found" }, 404)
        const leaf = url.searchParams.get("leaf")
        if (leaf !== null && (!/^\d+$/.test(leaf) || Number(leaf) < 1 || !Number.isSafeInteger(Number(leaf)))) {
          return json({ error: "Invalid branch ID" }, 400)
        }
        const result = await query<{ entries: TraceEntry[] }>("session.trace", { session_id: match[1] }, "session.trace_result")
        return json(buildTrace(result.entries, leaf === null ? undefined : Number(leaf)))
      } catch (error) {
        const status = error instanceof QueryError ? error.status : error instanceof RangeError ? 400 : 502
        return json({ error: error instanceof Error ? error.message : String(error) }, status)
      }
    },
  })
}

/** Lists the possible problems on the current branch of every root session in this workspace. */
export async function runTraceScan(args: string[]) {
  const { values } = parseArgs({ args, options: { json: { type: "boolean" }, help: { type: "boolean", short: "h" } } })
  if (values.help) {
    console.log("Usage: pylon-agent trace scan [--json]\nList possible agent problems on the current branch of each session in this workspace.")
    return
  }
  const { sessions } = await query<{ sessions: SessionInfo[] }>("session.list", { scope: "workspace" }, "session.list_result")
  const results: ({ id: string; title: string; problems: Problem[] } | { id: string; title: string; error: string })[] = []
  for (const session of sessions) {
    try {
      const { entries } = await query<{ entries: TraceEntry[] }>("session.trace", { session_id: session.id }, "session.trace_result")
      const { problems } = buildTrace(entries)
      if (problems.length) results.push({ id: session.id, title: session.title || session.first_prompt || session.id, problems })
    } catch (error) {
      // A session can be too large to trace or removed meanwhile. Say so and continue.
      results.push({ id: session.id, title: session.title || session.id, error: error instanceof Error ? error.message : String(error) })
    }
  }
  if (values.json) {
    console.log(JSON.stringify(results, null, 2))
    return
  }
  if (!results.length) {
    console.log(`No problems found in ${sessions.length} session${sessions.length === 1 ? "" : "s"}.`)
    return
  }
  for (const result of results) {
    console.log(`${result.id}  ${result.title}`)
    if ("error" in result) {
      console.log(`  could not read trace: ${result.error}`)
      continue
    }
    for (const problem of result.problems) {
      const detail = problem.detail?.split("\n", 1)[0]
      console.log(`  [${problem.severity}] #${problem.stepId} ${problem.title}${detail ? ` — ${detail}` : ""}`)
    }
  }
}

export function runTraceViewer(args: string[]) {
  const { values } = parseArgs({ args, options: { "no-open": { type: "boolean" }, help: { type: "boolean", short: "h" } } })
  if (values.help) {
    console.log("Usage: pylon-agent trace [--no-open]\nBrowse this workspace’s execution history. --no-open prints the local URL without launching a browser.")
    return
  }
  const server = startTraceViewer()
  console.log(`Pylon trace viewer ${server.url.href}  (Ctrl+C to stop)`)
  if (!values["no-open"]) {
    const opener = Bun.which(process.platform === "darwin" ? "open" : "xdg-open")
    if (opener) Bun.spawn([opener, server.url.href], { stdout: "ignore", stderr: "ignore" }).unref()
  }
}
