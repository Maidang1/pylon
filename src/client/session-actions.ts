import type { DaemonClient } from "./daemon-client"
import type { DaemonEnvelope } from "./protocol"

export const SESSION_COMMANDS = [
  { cmd: "/fork", takesArgs: true, desc: "Fork here or before a turn: /fork [--turn <id>] [title]" },
  { cmd: "/clone", takesArgs: true, desc: "Alias for /fork [--turn <id>] [title]" },
  { cmd: "/tree", takesArgs: true, desc: "List journal branches, or open a copy through a turn: /tree <id>" },
  { cmd: "/rename", takesArgs: true, desc: "Rename this session: /rename <title>" },
  { cmd: "/export", takesArgs: true, desc: "Export a local .html (default), .jsonl or .md file" },
  { cmd: "/import", takesArgs: true, desc: "Open a local .jsonl or .md file as a new session" },
  { cmd: "/copy", takesArgs: true, desc: "Copy the last assistant reply, or /copy all for the transcript" },
  { cmd: "/session", desc: "Show current session details" },
]

type Notice = (text: string) => void

export function runSessionCommand(
  text: string,
  client: Pick<DaemonClient, "send"> | null | undefined,
  notice: Notice,
): boolean {
  const [, head, rest = ""] = /^(\S+)(?:\s+([\s\S]*))?$/.exec(text.trim()) ?? []
  if (!SESSION_COMMANDS.some(({ cmd }) => cmd === head)) return false
  const arg = rest.trim()
  if (!client) notice("Session commands require a daemon connection.")
  else if (head === "/fork" || head === "/clone") {
    if (/^--turn(?:\s|$)/.test(arg)) {
      const match = /^--turn\s+([1-9]\d*)(?:\s+(.+))?$/.exec(arg)
      if (!match || !Number.isSafeInteger(Number(match[1]))) notice(`Usage: ${head} --turn <id> [title]`)
      else client.send("session.fork", { turn_id: Number(match[1]), ...(match[2] && { title: match[2] }) })
    } else client.send("session.fork", arg ? { title: arg } : {})
  } else if (head === "/tree") {
    if (!arg) client.send("session.tree")
    else if (/^[1-9]\d*$/.test(arg) && Number.isSafeInteger(Number(arg))) client.send("session.tree", { turn_id: Number(arg) })
    else notice("Usage: /tree [turn-id]")
  } else if (head === "/rename") {
    if (arg) client.send("session.rename", { title: arg })
    else notice("Usage: /rename <title>")
  } else if (head === "/import" || head === "/export") {
    const path = arg.replace(/^(["'])([\s\S]*)\1$/, "$2")
    if (!path && head === "/export") client.send("session.export")
    else if (path) client.send(`session.${head.slice(1)}`, { path })
    else notice(`Usage: ${head} <path.md|path.jsonl>`)
  } else if (head === "/copy") {
    if (!arg || arg === "all") client.send("session.copy", { scope: arg || "last" })
    else notice("Usage: /copy [all]")
  } else if (arg) notice(`Usage: ${head}`)
  else client.send("session.info")
  return true
}

interface TreeTurn {
  id: number
  label: string
  parent_turn_id: number | null
  active: boolean
}

function formatTree(turns: TreeTurn[], current: number | null): string {
  if (!turns.length) return "This session has no recorded turns."
  const children = new Map<number | null, TreeTurn[]>()
  for (const turn of turns) {
    const siblings = children.get(turn.parent_turn_id) ?? []
    siblings.push(turn)
    children.set(turn.parent_turn_id, siblings)
  }
  const lines: string[] = []
  const stack: Array<{ turn: TreeTurn; prefix: string; connector: string; indent: string }> = []
  function pushChildren(parent: number | null, prefix: string) {
    const group = children.get(parent) ?? []
    for (let i = group.length - 1; i >= 0; i--) {
      const last = i === group.length - 1
      // Straight runs of turns share a column. Indent only where history splits.
      const connector = group.length === 1 ? "" : last ? "└─ " : "├─ "
      const indent = group.length === 1 ? "" : last ? "   " : "│  "
      stack.push({ turn: group[i]!, prefix, connector, indent })
    }
  }
  pushChildren(null, "")
  while (stack.length) {
    const { turn, prefix, connector, indent } = stack.pop()!
    const state = turn.id === current ? " (current)" : turn.active ? "" : " (off branch)"
    lines.push(`${prefix}${connector}#${turn.id} ${turn.label}${state}`)
    pushChildren(turn.id, prefix + indent)
  }
  lines.push("Use /tree <id> to continue after a turn, or /fork --turn <id> to branch before it.")
  return lines.join("\n")
}

export function handleSessionEvent(
  event: DaemonEnvelope,
  notice: Notice,
  copyText: (text: string) => boolean,
): boolean {
  const p = event.payload
  switch (event.type) {
    case "session.tree_result":
      notice(formatTree(p.turns, p.current_turn_id))
      break
    case "session.info_result":
      notice(`${p.title}\nSession: ${p.session_id}\nWorkspace: ${p.workspace}\nModel: ${p.model}\nMode: ${p.mode}\nTurns: ${p.turn_count} · Tokens: ${p.total_tokens} · Kernel: ${p.kernel_alive ? "running" : "stopped"}`)
      break
    case "session.exported":
      notice(`Exported session to ${p.path}`)
      break
    case "session.renamed":
      notice(`Renamed session to ${p.title}`)
      break
    case "session.copied":
      try {
        notice(copyText(p.text) ? (p.scope === "all" ? "Copied session transcript." : "Copied last assistant reply.") : "Terminal clipboard is unavailable.")
      } catch (error) {
        notice(`Could not copy transcript: ${error}`)
      }
      break
    default:
      return false
  }
  return true
}
