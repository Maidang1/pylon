import { createCliRenderer, type CliRenderer, type CliRendererConfig } from "@opentui/core"
import type { DaemonEnvelope } from "./protocol"

type State = "idle" | "working" | "done" | "error"

export interface TerminalStatus {
  onEvent(event: DaemonEnvelope): void
  disconnect(): void
}

// Prime's four published states are a subset of the base protocol. An absent
// states field accepts all four; an explicit empty field accepts none.
function acceptedStates(sequence: string): Set<string> | undefined {
  if (!sequence.startsWith("\x1b]7501;") || Buffer.byteLength(sequence) > 4096) return
  const match = /^\x1b\]7501;([^\x1b\x07]*)(?:\x1b\\|\x07)$/.exec(sequence)
  if (!match) return
  const [marker, ...pairs] = match[1]!.split(":")
  if (marker?.trim() !== "?") return
  let states = new Set(["idle", "working", "done", "error"])
  for (const pair of pairs) {
    const equals = pair.indexOf("=")
    if (equals < 0 || pair.slice(0, equals).trim() !== "states") continue
    states = new Set(pair.slice(equals + 1).split(",").map(s => s.trim()).filter(Boolean))
  }
  return states
}

/** Use at interactive TUI startup, before OpenTUI sends its own capability queries. */
export async function createTerminalStatusRenderer(
  config: CliRendererConfig = {},
  enabled = process.env.PYLON_TERMINAL_STATUS === "1",
): Promise<{ renderer: CliRenderer; status?: TerminalStatus }> {
  if (!enabled || !(config.stdin ?? process.stdin).isTTY || !(config.stdout ?? process.stdout).isTTY) {
    return { renderer: await createCliRenderer(config) }
  }

  let renderer: CliRenderer | undefined
  let accepted: Set<string> | undefined
  let session: string | null = null
  let busy = false
  let settled: State = "idle"
  let written: State | undefined
  let closed = false
  let probing = true

  function publish() {
    if (closed || !accepted || !renderer?.capabilities?.program_status) return
    const current = busy ? "working" : settled
    const state = accepted.has(current) ? current : "idle"
    if (accepted.has(state) && state !== written && renderer.setProgramStatus({ state, app: "pylon" })) {
      written = state
    }
  }

  // Observe complete sequences before OpenTUI's capability handler consumes
  // them. Returning false preserves native capability detection and key input.
  function observe(sequence: string) {
    if (probing && !accepted) {
      accepted = acceptedStates(sequence)
      if (accepted) publish() // Native support may already be known.
    }
    return false
  }
  renderer = await createCliRenderer({ ...config, prependInputHandlers: [observe, ...(config.prependInputHandlers ?? [])] })
  const active = renderer
  active.on("capabilities", publish)
  publish() // A fast terminal can reply while createCliRenderer is resolving.
  function stopObserving() {
    probing = false
    active.removeInputHandler(observe)
  }
  const timeout = setTimeout(stopObserving, 250)
  active.once("destroy", () => {
    closed = true
    clearTimeout(timeout)
    stopObserving()
    active.off("capabilities", publish)
  })

  const status: TerminalStatus = {
    disconnect() {
      session = null
      busy = false
      settled = "idle"
      publish()
    },
    onEvent({ type, session_id, payload }) {
      if (type === "session.attached") {
        session = session_id
        busy = false
        settled = "idle"
        // The following snapshot carries the attached session's busy flag.
        return
      }
      if (!session || session_id !== session) return
      switch (type) {
        case "session.snapshot":
          if (typeof payload.busy !== "boolean") return
          if (!busy && payload.busy) settled = "idle"
          busy = payload.busy
          break
        case "daemon.status":
          if (payload.state !== "running" && payload.state !== "idle") return
          busy = payload.state === "running"
          if (busy) settled = "idle"
          break
        case "turn.finished":
          if (payload.outcome === "completed") settled = "done"
          else if (payload.outcome === "failed") settled = "error"
          else if (payload.outcome === "interrupted") settled = "idle"
          else return
          // A queued follow-up can inherit the busy slot. Publish the outcome
          // only after the daemon actually releases it.
          break
        default: return
      }
      publish()
    },
  }
  return { renderer, status }
}
