export type PermissionMode = "plan" | "ask" | "auto_edit" | "auto" | "full_access"
/** OS sandbox the daemon found at startup (session.snapshot `sandbox`). */
export type SandboxBackend = "bwrap" | "seatbelt" | "unavailable"

/** Shift+Tab order. */
export const PERMISSION_MODE_CYCLE: PermissionMode[] = ["ask", "auto_edit", "plan", "auto", "full_access"]

export function nextPermissionMode(mode: PermissionMode): PermissionMode {
  const idx = PERMISSION_MODE_CYCLE.indexOf(mode)
  return PERMISSION_MODE_CYCLE[(idx + 1) % PERMISSION_MODE_CYCLE.length]!
}

/** Modes whose Python kernel and shell commands run inside the OS sandbox. */
export function modeUsesSandbox(mode: PermissionMode): boolean {
  return mode === "plan" || mode === "ask" || mode === "auto_edit"
}
export type ApprovalDecision = "allow" | "always" | "reject"

export interface PyVarInfo {
  name: string
  type: string
  size: string
  preview: string
}

export interface SessionInfo {
  id: string
  title: string
  workspace: string
  first_prompt: string
  mode: PermissionMode
  turn_count: number
  created_at_ms: number
  updated_at_ms: number
  attached: boolean
}

/** A turn on the current path of the session file (for /rewind). */
export interface TurnInfo {
  id: number
  label: string
  has_files: boolean
  has_kernel: boolean
}

export interface RestoreResult {
  op: "undo" | "redo"
  entry_id: number
  turn_id: number
  redo_available: boolean
  files: { restored: string[]; deleted: string[]; note?: string }
  kernel: { reset: boolean; has_snapshot: boolean }
}

export interface RlmNode {
  id: string
  session_id: string
  name: string
  task: string
  status: "queued" | "running" | "done" | "failed" | "killed"
  duration: string
  tokens: string
  result: string
  logs: string[]
}

export interface BackgroundTaskInfo {
  id: string
  kind: "subagent" | "shell" | string
  name: string
  cmd: string
  status: "running" | "done" | "killed" | "failed" | string
  elapsed_ms: number
  summary: string
}

export interface RefineProposal {
  id: string
  kind: string
  target: string
  reason: string
  diff: string
  new_content: string
}

export interface ConfigSnapshot {
  base_url: string
  model: string
  has_api_key: boolean
  api_key_masked: string
}

export interface PendingApproval {
  call_id: string
  session_id: string
  /** `ptc.exec`: a model-written Python cell that would run outside the sandbox (`command` holds the code). */
  kind: "edit.replace" | "edit.create" | "fs.write" | "sh.run" | "sh.bg" | "fs.read" | "ptc.exec" | string
  path: string
  diff: string
  command: string
  outside_workspace: boolean
  /** The model asked to run this shell command outside the sandbox. */
  escalate: boolean
  /** Auto-mode reviewer could not decide or hit consecutive block limit; asking the user once. */
  review_fallback?: boolean
  justification: string
}

export interface DaemonEnvelope<T = Record<string, any>> {
  type: string
  session_id: string | null
  seq: number
  payload: T
}

export type TimelineEntry =
  | { id: string; kind: "user"; text: string }
  | { id: string; kind: "thinking"; text: string }
  | { id: string; kind: "assistant"; text: string }
  | {
      id: string
      kind: "ptc"
      execId: string
      code: string
      stdout: string
      error: string
      truncated: boolean
      durationMs: number
      ok: boolean | null
    }
  | {
      id: string
      kind: "shell"
      execId: string
      command: string
      stdout: string
      stderr: string
      exitCode: number | null
      durationMs: number
      timedOut: boolean
      cancelled: boolean
      truncated: boolean
    }
  | { id: string; kind: "compact"; summary: string }
  | { id: string; kind: "system"; text: string; tone?: "info" | "error" | "success" | "warn" }
