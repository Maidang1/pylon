import { createInterface, type Interface } from "node:readline"
import { DaemonClient } from "./daemon-client"
import type { DaemonEnvelope } from "./protocol"

const help = `pylon-agent rpc | pylon-agent --mode rpc

Local pylond protocol over UTF-8 JSON Lines. The caller has the same access
as a local daemon client. For ACP editors use pylon-agent acp.

Write one command per stdin line, for example
  {"type":"session.create","payload":{"title":"RPC session"}}
  {"type":"prompt.submit","payload":{"text":"Summarize this repository"}}

Read daemon envelopes from stdout: {type,session_id,seq,payload}. Direct replies
use seq 0. Session replay, streamed updates and unsolicited events share stdout.
Use native IDs such as call_id to answer approval.request via approval.resolve.
Project MCP trust requests require an explicit mcp.trust decision. The bridge
leaves these decisions to the controller. Diagnostics go to stderr.

The initial workspace is the current directory. Keep stdin open until the
events you need arrive (for prompts, turn.finished). EOF drains synchronous
replies and detaches. Active turns and pending approvals belong to pylond.
A lost daemon connection exits with status 1. Reattach by session ID to replay.`

export async function runRpc(args: string[]): Promise<void> {
  if (args.length === 1 && (args[0] === "--help" || args[0] === "-h")) {
    console.log(help)
    return
  }
  if (args.length) throw new Error("Usage: pylon-agent rpc [--help]")

  let input: Interface | undefined
  let disconnected = false
  let eofId: string | undefined
  const eofReply = (e: DaemonEnvelope) => eofId !== undefined && e.type === "rpc.flushed" && e.payload.request_id === eofId
  const client = new DaemonClient({
    onEvent(e) {
      if (!eofReply(e)) console.log(JSON.stringify(e))
    },
    onStateChange(state) {
      if (state === "reconnecting") {
        disconnected = true
        input?.close()
        client.close()
      }
    },
  })

  try {
    await client.connect()
    if (disconnected) throw new Error("RPC connection to pylond was lost")
    input = createInterface({ input: process.stdin, terminal: false, crlfDelay: Infinity })
    for await (const line of input) {
      if (!line.trim()) continue
      let frame
      try {
        frame = JSON.parse(line)
      } catch {
        throw new Error("Invalid RPC input: expected one JSON command per line")
      }
      if (!frame || typeof frame.type !== "string" || !frame.type ||
          (frame.payload !== undefined && (!frame.payload || typeof frame.payload !== "object" || Array.isArray(frame.payload)))) {
        throw new Error("Invalid RPC command: expected {type, payload?: object}")
      }
      // pylond also accepts command fields at the top level.
      client.send(frame.type, frame.payload ?? frame)
    }
    if (disconnected) throw new Error("RPC connection to pylond was lost")
    eofId = crypto.randomUUID()
    const drained = client.waitForEvent(eofReply)
    client.send("rpc.flush", { request_id: eofId })
    await drained
  } finally {
    input?.close()
    client.close()
  }
}
