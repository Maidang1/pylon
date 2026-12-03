/** @jsxImportSource @opentui/react */
import type { ConnectionState } from "../client/daemon-client"
import { modeUsesSandbox, type PermissionMode, type SandboxBackend } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface StatusBarProps {
  modelName: string
  projectName: string
  connState: ConnectionState
  varsCount: number
  bgRunningCount: number
  skillsCount: number
  skillsTotal?: number
  mcpReady?: number
  mcpEnabled?: number
  mcpFailed?: number
  mode: PermissionMode
  /** null until the first session.snapshot arrives. */
  sandbox?: SandboxBackend | null
  ctxPercent: number
  width?: number
  sessionId?: string
  shellMode?: boolean
}

const MODE_LABELS: Record<PermissionMode, string> = {
  plan: "Plan",
  ask: "Ask",
  auto_edit: "Auto-Edit",
  auto: "Auto",
  full_access: "Full Access",
}

const MODE_COLORS: Record<PermissionMode, string> = {
  plan: TUI_COLORS.purple,
  ask: TUI_COLORS.amber,
  auto_edit: TUI_COLORS.cyan,
  auto: TUI_COLORS.green,
  full_access: TUI_COLORS.red,
}

export function StatusBar({
  modelName,
  projectName,
  connState,
  varsCount,
  bgRunningCount,
  skillsCount,
  skillsTotal,
  mcpReady = 0,
  mcpEnabled = 0,
  mcpFailed = 0,
  mode,
  sandbox = null,
  ctxPercent,
  width = 120,
  shellMode = false,
}: StatusBarProps) {
  const modeLabel = MODE_LABELS[mode] ?? mode
  const modeColor = MODE_COLORS[mode] ?? TUI_COLORS.fg
  // A sandboxed mode without a sandbox: every Python cell needs approval instead.
  const sandboxMissing = sandbox === "unavailable" && modeUsesSandbox(mode)

  const shortModel = modelName.includes("/")
    ? modelName.slice(modelName.lastIndexOf("/") + 1)
    : modelName
  const compact = width < 90
  const filled = Math.min(5, Math.max(0, Math.round((ctxPercent / 100) * 5)))
  const bar = compact ? "" : `${"█".repeat(filled)}${"░".repeat(5 - filled)}`

  const ctxColor =
    ctxPercent >= 90
      ? TUI_COLORS.red
      : ctxPercent >= 70
        ? TUI_COLORS.amber
        : TUI_COLORS.green

  const connLabel =
    connState === "connected"
      ? "●"
      : connState === "disconnected"
        ? "○ 已断开"
        : "⟳ 重连中"
  const connColor =
    connState === "connected"
      ? TUI_COLORS.green
      : connState === "disconnected"
        ? TUI_COLORS.red
        : TUI_COLORS.amber

  const statusRow = (
    <box
      flexDirection="row"
      justifyContent="space-between"
      paddingLeft={1}
      paddingRight={1}
      height={1}
      flexShrink={0}
    >
      <box flexDirection="row" gap={1} minWidth={0} flexShrink={1}>
        <text fg={TUI_COLORS.accent} flexShrink={0}>{`◆ ${shortModel}`}</text>
        <text fg={TUI_COLORS.dimBorder} flexShrink={0}>│</text>
        <text fg={ctxColor} flexShrink={0}>{`${bar ? `${bar} ` : ""}${ctxPercent}%`}</text>
        <text fg={TUI_COLORS.dimBorder} flexShrink={0}>│</text>
        <text fg={TUI_COLORS.dim} flexShrink={0}>{`py ${varsCount}v`}</text>
        <text fg={TUI_COLORS.dimBorder} flexShrink={0}>│</text>
        <text fg={TUI_COLORS.dim} wrapMode="none">{projectName}</text>
        {bgRunningCount > 0 ? (
          <text fg={TUI_COLORS.cyan} flexShrink={0}>{`⟳ ${bgRunningCount} bg`}</text>
        ) : null}
        {skillsCount > 0 || (skillsTotal ?? 0) > 0 ? (
          <text fg={TUI_COLORS.purple} flexShrink={0}>
            {skillsTotal !== undefined ? `✦ ${skillsCount}/${skillsTotal} skills` : `✦ ${skillsCount} skills`}
          </text>
        ) : null}
        {mcpEnabled > 0 || mcpFailed > 0 ? (
          <text fg={mcpFailed > 0 ? TUI_COLORS.red : TUI_COLORS.cyan} flexShrink={0}>
            {`⚡ ${mcpReady}/${mcpEnabled} MCP`}
          </text>
        ) : null}
      </box>

      <box flexDirection="row" gap={1} flexShrink={0}>
        <text fg={modeColor}>{`● ${modeLabel}${compact ? "" : " ⇧Tab"}`}</text>
        {sandboxMissing ? <text fg={TUI_COLORS.red}>{compact ? "!sbx" : "无沙箱"}</text> : null}
        <text fg={connColor}>{connLabel}</text>
        <text fg={TUI_COLORS.dim}>?</text>
      </box>
    </box>
  )

  if (!shellMode) return statusRow

  return (
    <box flexDirection="column" flexShrink={0}>
      {statusRow}
      <box
        flexDirection="row"
        justifyContent="space-between"
        paddingLeft={1}
        paddingRight={1}
        height={1}
        flexShrink={0}
      >
        <text fg={TUI_COLORS.pink}>! for shell mode</text>
        <text fg={TUI_COLORS.dim}>esc / backspace to exit</text>
      </box>
    </box>
  )
}
