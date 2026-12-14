// Test-only daemon protocol support; not part of the installed runtime.
export type PermissionMode = "plan" | "ask" | "auto_edit" | "auto" | "full_access"
/** OS sandbox the daemon found at startup (session.snapshot `sandbox`). */
export type SandboxBackend = "bwrap" | "seatbelt" | "unavailable"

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
  cwd?: string
  oauth?: boolean
  url: string | null
  stderr: string
  logs: string
  tools_count: number
  tools: McpToolInfo[]
}

export interface SessionSnapshot {
  long_tasks_result?: boolean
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

export interface DaemonEnvelope<T = Record<string, any>> {
  type: string
  session_id: string | null
  seq: number
  payload: T
}
