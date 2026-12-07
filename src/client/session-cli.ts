import { resolve } from "node:path"
import { parseArgs } from "node:util"
import { DaemonClient } from "./daemon-client"
import type { SessionInfo, SessionSnapshot } from "./protocol"

async function sessionReply<T>(client: DaemonClient, type: string, send: () => void) {
  const pending = client.waitForEvent(event => event.seq === 0 && (event.type === type || event.type === "error"))
  send()
  const event = await pending
  if (event.type === "error") throw new Error(String(event.payload.message))
  return { ...event, payload: event.payload as T }
}

async function list(client: DaemonClient, all: boolean) {
  const reply = await sessionReply<{ sessions: SessionInfo[] }>(client, "session.list_result", () => {
    client.listSessions("", all ? "all" : "workspace")
  })
  return reply.payload.sessions
}

export async function sessionSnapshot(client: DaemonClient, id?: string, factory = false) {
  if (id === "latest") {
    id = (await list(client, false))[0]?.id
    if (!id) throw new Error("No sessions in this workspace")
  }
  return sessionReply<SessionSnapshot>(client, "session.snapshot", () => {
    if (id !== undefined) client.attachSession(id)
    else if (factory) client.send("session.create", { session_id: crypto.randomUUID(), title: "Factory run", factory_cli: true })
    else client.createSession("Headless session", crypto.randomUUID())
  })
}

export async function sessionCommand(command: string, args: string[]): Promise<true | { sessionId: string }> {
  const listing = command === "list"
  const resume = command === "resume" || command === "attach"
  const { values, positionals } = parseArgs({
    args, allowPositionals: true,
    options: { ...(!resume && { json: { type: "boolean" as const } }), ...(listing && { all: { type: "boolean" as const } }) },
  })
  if (positionals.length > (listing ? 0 : 1)) throw new Error(`Unexpected arguments to ${command}`)
  const client = new DaemonClient()
  try {
    await client.connect()
    if (listing) {
      const sessions = await list(client, !!values.all)
      if (values.json) console.log(JSON.stringify(sessions))
      else for (const s of sessions) console.log(`${s.id}\t${s.title}\t${s.turn_count}\t${s.workspace}`)
      return true
    }

    const { payload } = await sessionSnapshot(client, positionals[0] ?? "latest")
    if (resume) return { sessionId: payload.session_id }
    if (values.json) console.log(JSON.stringify(payload))
    else console.log([`Session  ${payload.session_id} (${payload.title})`, `Workspace  ${payload.workspace}`,
      `State  ${payload.busy ? "running" : "idle"}`, `Mode  ${payload.mode}`, `Model  ${payload.model}`].join("\n"))
    return true
  } finally {
    client.close()
  }
}

export async function archiveCommand(command: string, args: string[], openFork = false): Promise<true | { sessionId: string }> {
  const { values, positionals: [source, destination, ...extra] } = parseArgs({
    args, allowPositionals: true,
    options: { json: { type: "boolean" }, ...(command === "fork" && { turn: { type: "string" as const } }) },
  })
  if (!source || extra.length || (command === "import" && destination)) {
    throw new Error("Usage: session export ID [PATH] | import PATH | fork ID [TITLE] [--turn N] | rename ID TITLE")
  }
  if (command === "rename" && !destination) throw new Error("Usage: session rename ID TITLE")
  const turn = values.turn === undefined ? undefined : Number(values.turn)
  if (turn !== undefined && (!Number.isSafeInteger(turn) || turn < 1)) throw new Error("--turn requires a positive turn ID")
  const client = new DaemonClient()
  try {
    await client.connect()
    if (command === "import") {
      // The workspace's default session supplies the destination workspace for the import.
      await sessionReply(client, "session.snapshot", () => client.attachSession("latest"))
    } else await sessionSnapshot(client, source)
    if (command === "export") {
      const result = await sessionReply<{ path: string }>(client, "session.exported", () =>
        client.send("session.export", destination ? { path: resolve(destination) } : {}))
      console.log(values.json ? JSON.stringify(result.payload) : result.payload.path)
    } else if (command === "rename") {
      const result = await sessionReply<{ title: string }>(client, "session.renamed", () => client.send("session.rename", { title: destination }))
      console.log(values.json ? JSON.stringify(result.payload) : result.payload.title)
    } else {
      const result = await sessionReply<SessionSnapshot>(client, "session.snapshot", () =>
        command === "import" ? client.send("session.import", { path: resolve(source) })
          : client.send("session.fork", { turn_id: turn, title: destination }))
      if (openFork) return { sessionId: result.payload.session_id }
      console.log(values.json ? JSON.stringify(result.payload) : result.payload.session_id)
    }
    return true
  } finally { client.close() }
}

export async function controlCommand(command: "send" | "stop", args: string[]) {
  const { values, positionals: [id, ...words] } = parseArgs({
    args, allowPositionals: true,
    options: {
      json: { type: "boolean" },
      ...(command === "send" && {
        steer: { type: "boolean" as const },
        "follow-up": { type: "boolean" as const },
        message: { type: "string" as const },
      }),
    },
  })
  if (!id) throw new Error(`Usage: pylon-agent ${command} SESSION${command === "send" ? " MESSAGE" : ""}`)
  if (command === "stop" && words.length) throw new Error("Usage: pylon-agent stop SESSION")
  let message = ""
  if (command === "send") {
    if (values.steer && values["follow-up"]) throw new Error("Select one delivery mode")
    if (values.message !== undefined && words.length) throw new Error("Provide one message")
    message = typeof values.message === "string" ? values.message : words.join(" ")
    if (!message.trim()) throw new Error("Provide a message to send")
  }
  const client = new DaemonClient()
  try {
    await client.connect()
    const snapshot = await sessionSnapshot(client, id)
    const session_id = snapshot.payload.session_id
    if (command === "stop") {
      const { payload } = await sessionReply<{ was_busy: boolean; discarded: number }>(client, "prompt.stopped", () => client.send("prompt.stop"))
      console.log(values.json ? JSON.stringify({ session_id, ...payload }) : `${session_id}: ${payload.was_busy ? "stop requested" : "idle"}; discarded ${payload.discarded} pending`)
    } else {
      const { payload } = await sessionReply<{ delivery: string }>(client, "prompt.received", () =>
        client.send(values["follow-up"] ? "prompt.queue" : "prompt.steer", { text: message }))
      console.log(values.json ? JSON.stringify({ session_id, ...payload }) : `${session_id}: ${payload.delivery}`)
    }
    return true
  } finally {
    client.close()
  }
}
