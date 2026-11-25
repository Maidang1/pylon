/** @jsxImportSource @opentui/react */
import type { PermissionMode } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface StatusBarProps {
  sessionId: string
  varsCount: number
  bgRunningCount: number
  skillsCount: number
  mode: PermissionMode
  ctxPercent: number
}

export function StatusBar({
  sessionId,
  varsCount,
  bgRunningCount,
  skillsCount,
  mode,
  ctxPercent,
}: StatusBarProps) {
  const modeLabel = mode === "ask" ? "Ask" : mode === "auto_edit" ? "Auto-Edit" : "Plan"
  const modeColor =
    mode === "ask" ? TUI_COLORS.amber : mode === "auto_edit" ? TUI_COLORS.cyan : TUI_COLORS.purple

  const filled = Math.min(10, Math.max(0, Math.round(ctxPercent / 10)))
  const bar = `${"█".repeat(filled)}${"░".repeat(10 - filled)}`

  return (
    <box
      flexDirection="row"
      justifyContent="space-between"
      paddingLeft={1}
      paddingRight={1}
      height={1}
      flexShrink={0}
    >
      <text fg={TUI_COLORS.dim}>
        {`${sessionId} │ ● py3.12 (${varsCount}v) │ bg:${bgRunningCount} (Ctrl+B) │ skills:${skillsCount} │ ctx [${bar} ${ctxPercent}%]`}
      </text>
      <text fg={modeColor}>{`[?] Help │ [Mode: ${modeLabel}] ⇧Tab`}</text>
    </box>
  )
}
