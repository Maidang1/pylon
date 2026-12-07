import { Writable } from "node:stream"
import { isAbsolute } from "node:path"
import { realpath } from "node:fs/promises"
import { agent, ndJsonStream, PROTOCOL_VERSION, RequestError, type AgentContext, type NewSessionRequest, type SessionUpdate } from "@agentclientprotocol/sdk"
import { DaemonClient } from "./daemon-client"
import { sessionSnapshot } from "./session-cli"
import type { DaemonEnvelope, SessionInfo } from "./protocol"
import { getPylonVersion } from "./embedded-runtime"

type EditorSession = { daemon: DaemonClient; busy: boolean; error: string; outcome?: string }

function updateFor(ev: DaemonEnvelope): SessionUpdate | undefined {
  const p = ev.payload
  if (ev.type === "llm.text_delta" || ev.type === "llm.reasoning_delta") {
    return { sessionUpdate: ev.type === "llm.text_delta" ? "agent_message_chunk" : "agent_thought_chunk",
      content: { type: "text", text: String(p.delta) } }
  }
  if (ev.type === "ptc.exec_start") return { sessionUpdate: "tool_call", toolCallId: String(p.exec_id ?? p.id),
    title: "Python", kind: "execute", status: "in_progress", rawInput: { code: p.code } }
  if (ev.type === "ptc.exec_end") return { sessionUpdate: "tool_call_update", toolCallId: String(p.exec_id ?? p.id),
    status: p.ok ? "completed" : "failed", rawOutput: { stdout: p.stdout, error: p.error } }
}

function replayUpdate(ev: DaemonEnvelope): SessionUpdate | undefined {
  if (ev.type === "user.message" || ev.type === "llm.text_done" || ev.type === "llm.reasoning_done") {
    const sessionUpdate = ev.type === "user.message" ? "user_message_chunk"
      : ev.type === "llm.text_done" ? "agent_message_chunk" : "agent_thought_chunk"
    return { sessionUpdate, content: { type: "text", text: String(ev.payload.text) } }
  }
  if (ev.type.startsWith("ptc.")) return updateFor(ev)
}

async function permission(ctx: AgentContext, session: EditorSession, ev: DaemonEnvelope) {
  const p = ev.payload
  const response = await ctx.request("session/request_permission", {
    sessionId: ev.session_id!,
    toolCall: { toolCallId: String(p.call_id), title: [p.kind, p.path || p.command || p.mcp_tool].filter(Boolean).join(" · "),
      rawInput: { path: p.path, command: p.command, diff: p.diff, justification: p.justification, escalate: p.escalate } },
    options: [{ optionId: "allow", kind: "allow_once", name: "Allow once" }, { optionId: "reject", kind: "reject_once", name: "Reject" }],
  }).catch(() => undefined)
  if (session.busy && session.daemon.getConnectionState() === "connected") {
    const approved = response?.outcome.outcome === "selected" && response.outcome.optionId === "allow"
    session.daemon.resolveApproval(String(p.call_id), approved ? "allow" : "reject")
  }
}

/** Local stdio transport for ACP v1 editors. The daemon remains the permission authority. */
export async function runAcp() {
  const app = agent({ name: "pylon" })
  const sessions = new Map<string, EditorSession>()
  let initialized = false
  app.onRequest("initialize", () => {
    initialized = true
    return { protocolVersion: PROTOCOL_VERSION, agentInfo: { name: "pylon", version: getPylonVersion() },
      authMethods: [], agentCapabilities: { loadSession: true, promptCapabilities: { image: true, embeddedContext: true }, sessionCapabilities: { close: {}, list: {} } } }
  })
  const get = (id: string) => {
    const session = sessions.get(id)
    if (!session) throw new RequestError(-32002, "Unknown ACP session")
    return session
  }
  async function openSession(params: NewSessionRequest, client: AgentContext, id?: string) {
    if (!initialized) throw RequestError.invalidRequest(undefined, "Initialize first.")
    if (!isAbsolute(params.cwd)) throw RequestError.invalidParams(undefined, "cwd must be absolute")
    if (params.additionalDirectories?.length) throw RequestError.invalidParams(undefined, "Only the session workspace is supported.")
    if (id && sessions.has(id)) throw RequestError.invalidRequest(undefined, "Session is already open.")
    if (params.mcpServers.length) throw RequestError.invalidParams(undefined, "Use local Pylon MCP configuration for this workspace.")
    let replay: SessionUpdate[] | undefined = id ? [] : undefined
    const daemon = new DaemonClient({ workspace: params.cwd, onEvent: ev => {
      if (replay && ev.session_id === id) {
        const update = replayUpdate(ev)
        if (update) replay.push(update)
        return
      }
      const session = sessions.get(ev.session_id ?? "")
      if (!session?.busy) return
      if (ev.type === "turn.finished") session.outcome = String(ev.payload.outcome)
      if (ev.type === "error") session.error = String(ev.payload.message)
      if (ev.type === "approval.request") void permission(client, session, ev).catch(e => console.error(String(e)))
      const update = updateFor(ev)
      if (update) void client.notify("session/update", { sessionId: ev.session_id!, update }).catch(e => console.error(String(e)))
    } })
    try {
      await daemon.connect()
      const snapshot = await sessionSnapshot(daemon, id)
      if (id && (snapshot.payload.session_id !== id || await realpath(snapshot.payload.workspace) !== await realpath(params.cwd))) {
        throw RequestError.invalidParams(undefined, "Session does not belong to the requested workspace.")
      }
      if (snapshot.payload.busy) throw RequestError.invalidRequest(undefined, "Session has a running turn.")
      if (replay && id) {
        for (const update of replay) await client.notify("session/update", { sessionId: id, update })
        replay = undefined
      }
      const sessionId = snapshot.payload.session_id
      sessions.set(sessionId, { daemon, busy: false, error: "" })
      return { sessionId }
    } catch (e) { daemon.close(); throw e }
  }
  app.onRequest("session/new", ({ params, client }) => openSession(params, client))
  app.onRequest("session/load", async ({ params, client }) => {
    await openSession(params, client, params.sessionId)
    return {}
  })
  app.onRequest("session/list", async ({ params }) => {
    if (!initialized) throw RequestError.invalidRequest(undefined, "Initialize first.")
    if (params.cwd && !isAbsolute(params.cwd)) throw RequestError.invalidParams(undefined, "cwd must be absolute")
    const daemon = new DaemonClient({ workspace: params.cwd ?? process.cwd() })
    try {
      await daemon.connect()
      const listed = daemon.waitForEvent(ev => ev.type === "session.list_result" || ev.type === "error")
      daemon.listSessions("", params.cwd ? "workspace" : "all")
      const ev = await listed
      if (ev.type === "error") throw new Error(String(ev.payload.message))
      return { sessions: (ev.payload.sessions as SessionInfo[]).map(s => ({
        sessionId: s.id, cwd: s.workspace, title: s.title, updatedAt: new Date(s.updated_at_ms).toISOString(),
      })) }
    } finally { daemon.close() }
  })
  app.onRequest("session/prompt", async ({ params }) => {
    const session = get(params.sessionId)
    if (session.busy) throw RequestError.invalidRequest(undefined, "A prompt is already running")
    const text: string[] = []
    const images: string[] = []
    for (const block of params.prompt) {
      if (block.type === "text") text.push(block.text)
      else if (block.type === "image") images.push(`data:${block.mimeType};base64,${block.data}`)
      else if (block.type === "resource" && "text" in block.resource) text.push(block.resource.uri + "\n" + block.resource.text)
      else if (block.type === "resource_link") text.push(block.uri)
      else throw RequestError.invalidParams(undefined, "Unsupported prompt content")
    }
    if (!text.join("").trim() && !images.length) throw RequestError.invalidParams(undefined, "Empty prompt")
    const daemon = session.daemon
    session.busy = true
    session.error = ""
    session.outcome = undefined
    try {
      const idle = daemon.waitForEvent(ev => ev.seq === 0 && ev.type === "error" ||
        ev.type === "daemon.status" && ev.payload.state === "idle" && !!session.outcome, null)
      daemon.send("prompt.submit", { text: text.join("\n\n"), ...(images.length && { images }), literal: true })
      const last = await idle
      if (last.type === "error" || session.outcome === "failed") throw new Error(session.error || String(last.payload.message ?? "Prompt failed"))
      return { stopReason: session.outcome === "interrupted" ? "cancelled" : "end_turn" }
    } finally { session.busy = false }
  })
  app.onNotification("session/cancel", ({ params }) => {
    const session = get(params.sessionId)
    if (session.busy) session.daemon.interruptStream()
  })
  function closeSession(id: string) {
    const session = sessions.get(id)
    if (session?.busy && session.daemon.getConnectionState() === "connected") session.daemon.interruptStream()
    session?.daemon.close()
    sessions.delete(id)
  }
  app.onRequest("session/close", ({ params }) => { closeSession(params.sessionId); return {} })
  const output = Writable.toWeb(process.stdout) as WritableStream<Uint8Array>
  const connection = app.connect(ndJsonStream(output, Bun.stdin.stream()))
  try { await connection.closed } finally { for (const id of sessions.keys()) closeSession(id) }
}
