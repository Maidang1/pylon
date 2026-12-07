import { DaemonClient } from "./daemon-client"
import { workspaceDiff } from "./workspace-tools"
import type { DaemonEnvelope } from "./protocol"

export async function handleInspectCli(argv: string[]): Promise<boolean> {
  const [cmd, ...args] = argv
  if (!cmd || !["diff", "review", "prompt", "skills", "model"].includes(cmd)) return false
  const json = args.includes("--json")
  const positional = args.filter(arg => arg !== "--json")
  if (cmd === "model" ? positional[0] !== "list" || positional.length > 2 : cmd !== "review" && positional.length > 0) {
    throw new Error(cmd === "model" ? "Usage: pylon-agent model list [filter] [--json]" : `Usage: pylon-agent ${cmd} [--json]`)
  }

  const patch = cmd === "diff" || cmd === "review" ? await workspaceDiff(process.cwd()) : ""
  if (cmd === "diff" || (cmd === "review" && !patch)) {
    console.log(json ? JSON.stringify({ diff: patch }) : patch || "No workspace changes.")
    return true
  }
  const client = new DaemonClient()
  const request = async (send: () => void, match: (e: DaemonEnvelope) => boolean, timeout?: number) => {
    const pending = client.waitForEvent(e => match(e) || (e.type === "error" && (e.seq === 0 || cmd === "review")), timeout)
    send()
    const event = await pending
    if (event.type === "error") throw new Error(String(event.payload.message))
    return event.payload
  }
  try {
    await client.connect()
    let value: unknown
    let display: string
    if (cmd === "model") {
      const request_id = crypto.randomUUID()
      const result = await request(() => client.listModels({ request_id }), e => e.type === "config.models.result" && e.payload.request_id === request_id, 60_000)
      if (result.error) throw new Error(result.error)
      const models = (result.models as string[]).filter(id => id.toLowerCase().includes((positional[1] ?? "").toLowerCase()))
      value = models
      display = models.join("\n")
    } else {
      // Prompt and skill inspection reflect the latest session's visibility settings.
      // A review gets its own root so a busy conversation stays available.
      await request(
        () => cmd === "review" ? client.createSession("Review", crypto.randomUUID()) : client.attachSession("latest"),
        e => e.type === "session.snapshot",
      )
      if (cmd === "skills") {
        const res = await request(() => client.skillsList(), e => e.type === "skills.state")
        value = res
        display = res.skills.map((s: Record<string, unknown>) => `${s.name}\t${s.visibility}\t${s.path}`).join("\n")
      } else {
        const review = cmd === "review"
        const content = [positional.join(" "), patch].filter(Boolean).join("\n\n")
        const res = await request(
          () => client.send(review ? "review.run" : "prompt.inspect", review ? { text: content } : {}),
          e => e.type === (review ? "consult.answer" : "prompt.instructions"),
          review ? 600_000 : 5000,
        )
        value = res
        display = String(res.text)
      }
    }
    console.log(json ? JSON.stringify(value) : display)
    return true
  } finally {
    client.close()
  }
}
