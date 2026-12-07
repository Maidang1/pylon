import { parseArgs } from "node:util"
import { DaemonClient } from "./daemon-client"
import type { DaemonEnvelope } from "./protocol"
import { sessionSnapshot } from "./session-cli"

async function readPrompt(words: string[]) {
  const stdin = words.length === 1 && words[0] === "-" || !words.length && !process.stdin.isTTY
  const prompt = stdin ? await Bun.stdin.text() : words.join(" ")
  if (!prompt.trim()) throw new Error("Provide a prompt as an argument or on stdin")
  return prompt
}

export async function headlessCommand(args: string[]): Promise<number> {
  const { values, positionals } = parseArgs({
    args, allowPositionals: true,
    options: {
      jsonl: { type: "boolean" }, json: { type: "boolean" },
      session: { type: "string" }, resume: { type: "string", short: "r" }, continue: { type: "boolean", short: "c" },
    },
  })
  if ([values.session, values.resume, values.continue].filter(v => v !== undefined).length > 1) {
    throw new Error("Select one session to resume")
  }
  const prompt = await readPrompt(positionals)
  return runHeadlessTurn(prompt, {
    session: values.session ?? values.resume ?? (values.continue ? "latest" : undefined),
    jsonl: values.jsonl || values.json,
  })
}

export async function runHeadlessTurn(prompt: string, options: {
  session?: string, jsonl?: boolean, factory?: boolean,
  onSession?: (id: string) => void, onEvent?: (event: DaemonEnvelope) => void,
  onApproval?: (payload: DaemonEnvelope["payload"], signal: AbortSignal) => Promise<boolean>,
}): Promise<number> {
  const trimmed = prompt.trim()
  let directPython = false
  const jsonl = options.jsonl
  let accepted = false
  let interrupted = false
  let answer = ""
  let outcome: string | undefined
  let errorMessage = ""
  let released = false
  let sessionId: string | undefined
  const beforeAck: DaemonEnvelope[] = []
  const approvalStop = new AbortController()
  let approvals = Promise.resolve()
  function consume(event: DaemonEnvelope) {
    if (event.type === "daemon.status") released = event.payload.state === "idle" || outcome !== undefined
    if (outcome) return
    if (jsonl) console.log(JSON.stringify(event))
    options.onEvent?.(event)
    switch (event.type) {
      case "llm.usage": answer = ""; break
      case "llm.text_done": answer = String(event.payload.text); break
      case "ptc.exec_end":
        if (directPython) {
          const result = event.payload
          if (!jsonl) {
            process.stdout.write(String(result.stdout ?? "") + String(result.subprocess_output ?? ""))
            process.stderr.write(String(result.stderr ?? ""))
          }
          if (result.ok === false && result.error) {
            errorMessage = String(result.error)
            console.error(errorMessage)
          }
        }
        break
      case "turn.finished": outcome = String(event.payload.outcome); break
      case "error":
        errorMessage = String(event.payload.message)
        console.error(errorMessage)
        break
      case "approval.request":
        if (options.onApproval) {
          const ask = options.onApproval
          approvals = approvals.then(async () => {
            if (approvalStop.signal.aborted) return
            const allow = await ask(event.payload, approvalStop.signal).catch(() => false)
            if (!approvalStop.signal.aborted) client.resolveApproval(event.payload.call_id, allow ? "allow" : "reject")
          }).catch(error => console.error(String(error)))
          break
        }
        console.error("Rejected approval request in headless mode")
        client.resolveApproval(event.payload.call_id, "reject", "No interactive approval in headless mode")
        break
    }
  }
  const client = new DaemonClient({
    onEvent(event) {
      if (!sessionId || event.session_id !== sessionId) return
      if (event.type === "turn.accepted") {
        accepted = true
        if (jsonl) console.log(JSON.stringify(event))
        for (const frame of beforeAck) consume(frame)
        beforeAck.length = 0
        if (interrupted && !outcome) client.interruptStream()
      } else if (event.seq > 0) {
        if (accepted) consume(event)
        else beforeAck.push(event)
      }
    },
  })
  const interrupt = () => {
    interrupted = true
    approvalStop.abort()
    if (accepted && !outcome) client.interruptStream()
  }
  try {
    await client.connect()
    const snapshot = await sessionSnapshot(client, options.session, options.factory)
    if (options.factory && !snapshot.payload.factory_cli) throw new Error("Restart pylond with a version that supports Factory CLI")
    directPython = snapshot.payload.parent_id === null && trimmed.startsWith("!") && trimmed.length > 1
    if (snapshot.payload.busy) throw new Error(`Session ${snapshot.payload.session_id} is busy`)
    sessionId = snapshot.payload.session_id
    options.onSession?.(sessionId)
    if (jsonl) console.log(JSON.stringify(snapshot))
    process.once("SIGINT", interrupt)
    // The next status marks the idle or queued handoff after the index update.
    const ended = client.waitForEvent(event => {
      if (event.type === "error" && event.seq === 0) return true
      if (event.session_id !== sessionId) return false
      return accepted && released
    }, null)
    client.submitPrompt(prompt)
    const last = await ended
    if (last.type === "error") throw new Error(String(last.payload.message))
    if (outcome === "interrupted" || interrupted) return 130
    if (outcome === "failed") {
      if (!errorMessage) console.error("Turn failed")
      return 1
    }
    if (outcome !== "completed") throw new Error("Missing turn outcome. Restart pylond with this installation.")
    if (!jsonl && answer) process.stdout.write(answer.endsWith("\n") ? answer : answer + "\n")
    return 0
  } finally {
    approvalStop.abort()
    process.off("SIGINT", interrupt)
    client.close()
  }
}
