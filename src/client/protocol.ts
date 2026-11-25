export type PermissionMode = "ask" | "auto_edit" | "plan"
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
  mode: PermissionMode
  event_count: number
  attached: boolean
}

export interface RlmNode {
  id: string
  name: string
  task: string
  status: "running" | "done" | "failed"
  duration: string
  tokens: string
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
  kind: "edit.replace" | "edit.create" | "sh.run" | string
  path: string
  diff: string
  command: string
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
  | { id: string; kind: "compact"; summary: string }
  | { id: string; kind: "system"; text: string; tone?: "info" | "error" | "success" | "warn" }
