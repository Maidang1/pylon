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
  return mode !== "full_access"
}
export type ApprovalDecision = "allow" | "always" | "reject"

export type SkillVisibility = "auto" | "manual" | "model" | "off"
export type SkillSource = "user" | "claude_user" | "project" | "claude_project" | "agents_project" | "prime_project" | "bundled"
export type SkillVisibilityScope = "session" | "project" | "user"

export interface SkillSummary {
  kind?: "skill" | "prompt" | "command"
  entrypoint?: string | null
  name: string
  source: SkillSource | string
  dir: string
  path: string
  description: string
  argument_hint: string | null
  context: "inline" | "fork" | string
  visibility: SkillVisibility
  visibility_origin: string
  valid: boolean
  error: string | null
  shadowed_by: string | null
  body: string
  ignored_fields: string[]
}

export interface SkillsState {
  model_visible: number
  total: number
  skills_count: number
  index_truncated: boolean
  applied?: string
  diagnostics: string[]
  skills: SkillSummary[]
}

export type McpServerStatus = "connecting" | "ready" | "failed" | "disabled" | "untrusted"

export interface McpToolInfo {
  name: string
  description: string
  read_only: boolean
  disabled: boolean
}

export interface McpServerInfo {
  name: string
  source: "user" | "project" | string
  transport: "stdio" | "http" | string
  status: McpServerStatus
  enabled: boolean
  trusted: boolean
  trust_pending: boolean
  error: string | null
  command: string | null
  url: string | null
  stderr: string
  logs: string
  tools_count: number
  tools: McpToolInfo[]
}

export interface McpState {
  ready: number
  enabled: number
  failed: number
  diagnostics: string[]
  servers: McpServerInfo[]
}

export interface McpTrustRequest {
  server: string
  transport: "stdio" | "http" | string
  command?: string
  url?: string
}

export interface SessionSnapshot {
  factory_cli?: boolean
  session_id: string
  workspace: string
  title: string
  parent_id: string | null
  max_depth?: number
  mode: PermissionMode
  sandbox: SandboxBackend
  model: string
  skills_count: number
  skills_model_visible?: number
  skills_total?: number
  mcp_ready?: number
  mcp_enabled?: number
  mcp_failed?: number
  history_bytes: number
  compact_threshold: number
  busy: boolean
  kernel_alive: boolean
}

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
  mcp_side_effects?: Array<{ server: string; tool: string; ts_ms: number }>
}

export interface RlmNode {
  id: string
  session_id: string
  parent_session_id: string
  name: string
  task: string
  status: "queued" | "running" | "done" | "failed" | "killed" | "unknown"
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
  provider?: "responses" | "anthropic"
  service_tier?: string
  reasoning_effort?: string
  base_url: string
  model: string
  has_api_key: boolean
  api_key_masked: string
}

export interface PendingApproval {
  call_id: string
  session_id: string
  /** `ptc.exec`: a model-written Python cell that would run outside the sandbox (`command` holds the code). */
  kind: "edit.replace" | "edit.create" | "fs.write" | "sh.run" | "sh.bg" | "fs.read" | "ptc.exec" | "mcp.call" | string
  path: string
  diff: string
  command: string
  mcp_server?: string
  mcp_tool?: string
  mcp_description?: string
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
      spawnedSubagents?: number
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
  | { id: string; kind: "skill"; name: string; source: string; via: string }
  | {
      id: string
      kind: "mcp"
      callId: string
      server: string
      tool: string
      argsSummary: string
      readOnly: boolean
      durationMs: number | null
      ok: boolean | null
      error: string
    }
  | { id: string; kind: "system"; text: string; tone?: "info" | "error" | "success" | "warn" }
