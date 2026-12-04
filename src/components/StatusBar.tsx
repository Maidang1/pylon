/** @jsxImportSource @opentui/react */
import type { ConnectionState } from "../client/daemon-client"
import { modeUsesSandbox, type PermissionMode, type SandboxBackend } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface StatusBarProps {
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

  const compact = width < 90
  const filled = Math.min(5, Math.max(0, Math.round((ctxPercent / 100) * 5)))
  const bar = compact ? "" : `${"█".repeat(filled)}${"░".repeat(5 - filled)}`

  const ctxColor =
    ctxPercent >= 90
      ? TUI_COLORS.red
      : ctxPercent >= 70
        ? TUI_COLORS.amber
        : TUI_COLORS.green

  const connLabel = {
    connected: "●",
    connecting: "⟳ 连接中",
    reconnecting: "⟳ 重连中",
    disconnected: "○ 已断开",
  }[connState]
  const connColor =
    connState === "connected"
      ? TUI_COLORS.green
      : connState === "disconnected"
        ? TUI_COLORS.red
        : TUI_COLORS.amber

  const modeText = `● ${modeLabel}${compact ? "" : " ⇧Tab"}`
  const sandboxText = sandboxMissing ? (compact ? "!sbx" : "无沙箱") : ""
  const ctxText = `${bar ? `${bar} ` : ""}${ctxPercent}% ctx`
  const help = compact ? "?" : "? 帮助"
  const required = [modeText, sandboxText, connLabel, ctxText, help].filter(Boolean)
  // Count terminal cells so double-width labels reserve their full space.
  let available = width - 2 - Bun.stringWidth(required.join("  "))
  const indicators = [
    { text: `⟳ ${bgRunningCount} bg`, color: TUI_COLORS.cyan, visible: bgRunningCount > 0 },
    {
      text: `⚡ ${mcpReady}/${mcpEnabled} MCP`,
      color: mcpFailed ? TUI_COLORS.red : TUI_COLORS.cyan,
      visible: mcpEnabled > 0 || mcpFailed > 0,
    },
    { text: `py ${varsCount}v`, color: TUI_COLORS.dim, visible: true },
    {
      text: `✦ ${skillsCount}${skillsTotal === undefined ? "" : `/${skillsTotal}`} skills`,
      color: TUI_COLORS.purple,
      visible: skillsCount > 0 || (skillsTotal ?? 0) > 0,
    },
  ].filter(({ text, visible }) => {
    const cells = Bun.stringWidth(text) + 2
    if (!visible || cells > available) return false
    available -= cells
    return true
  })

  return (
    <box flexDirection="column" flexShrink={0} paddingX={1}>
      {shellMode && (
        <box flexDirection="row" justifyContent="space-between" gap={1}>
          <text fg={TUI_COLORS.pink}>! Shell</text>
          <text fg={TUI_COLORS.dim}>Esc / Backspace 退出</text>
        </box>
      )}
      <box flexDirection="row" flexWrap="wrap" justifyContent="space-between">
        <box flexDirection="row" gap={2} flexShrink={0}>
          <text fg={modeColor}>{modeText}</text>
          {sandboxMissing && <text fg={TUI_COLORS.red}>{sandboxText}</text>}
          <text fg={connColor}>{connLabel}</text>
        </box>
        <box flexDirection="row" gap={2} flexShrink={0}>
          {indicators.map(({ text, color }) => <text key={text} fg={color}>{text}</text>)}
          <text fg={ctxColor}>{ctxText}</text>
          <text fg={TUI_COLORS.dim}>{help}</text>
        </box>
      </box>
    </box>
  )
}
