/** @jsxImportSource @opentui/react */
import type { SyntaxStyle } from "@opentui/core"
import type { PendingApproval } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface DiffApprovalModalProps {
  queue: PendingApproval[]
  diffView: "unified" | "split"
  rejectMode: boolean
  rejectReason: string
  syntaxStyle: SyntaxStyle
}

export function DiffApprovalModal({
  queue,
  diffView,
  rejectMode,
  rejectReason,
  syntaxStyle,
}: DiffApprovalModalProps) {
  const current = queue[0]
  if (!current) return null

  const isShell = current.kind === "sh.run"
  const title = isShell
    ? `[1/${queue.length}] Shell · sh.run`
    : `[1/${queue.length}] Edit · ${current.path}`

  return (
    <box
      border
      borderStyle="rounded"
      borderColor={isShell ? TUI_COLORS.cyan : TUI_COLORS.amber}
      title={title}
      bottomTitle={isShell ? "cwd: workspace" : `[${diffView}]`}
      bottomTitleAlignment="right"
      marginLeft={1}
      marginRight={1}
      marginBottom={1}
      paddingLeft={1}
      paddingRight={1}
      flexDirection="column"
      flexShrink={0}
    >
      {isShell ? (
        <text fg={TUI_COLORS.cyan}>{`$ ${current.command}`}</text>
      ) : (
        <diff
          diff={current.diff}
          view={diffView}
          showLineNumbers
          syntaxStyle={syntaxStyle}
          addedBg={TUI_COLORS.greenBg}
          removedBg={TUI_COLORS.redBg}
          addedSignColor={TUI_COLORS.green}
          removedSignColor={TUI_COLORS.red}
          height={Math.min(12, Math.max(4, current.diff.split("\n").length + 1))}
        />
      )}

      {rejectMode ? (
        <text fg={TUI_COLORS.red}>
          {`Reject reason (Enter send · Esc cancel): ${rejectReason}█`}
        </text>
      ) : isShell ? (
        <text fg={TUI_COLORS.green}>
          {`❯ [r] Run command   [x] Skip   (call:${current.call_id})`}
        </text>
      ) : (
        <text fg={TUI_COLORS.green}>
          {`❯ [y] Allow once   [a] Always allow edit.*   [n] Reject + reason   [v] Unified/Split`}
        </text>
      )}
    </box>
  )
}
