/** @jsxImportSource @opentui/react */
import type { SessionInfo } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface SessionsModalProps {
  visible: boolean
  sessions: SessionInfo[]
  onAttach: (sessionId: string) => void
  onCreateNew: () => void
}

export function SessionsModal({ visible, sessions, onAttach }: SessionsModalProps) {
  if (!visible) return null

  return (
    <box
      border={["top"]}
      borderColor={TUI_COLORS.dimBorder}
      paddingLeft={1}
      paddingRight={1}
      paddingTop={0}
      paddingBottom={0}
      flexDirection="column"
      flexShrink={0}
    >
      <box flexDirection="row" justifyContent="space-between" gap={2} marginBottom={0} flexShrink={0}>
        <text fg={TUI_COLORS.green}>Daemon Sessions (/sessions)</text>
        <text fg={TUI_COLORS.dim}>Enter 切换 · c 新建 · Esc 关闭</text>
      </box>

      {sessions.length === 0 ? (
        <text fg={TUI_COLORS.dim}>No persisted sessions found.</text>
      ) : (
        <select
          backgroundColor="transparent"
          focusedBackgroundColor="transparent"
          focused
          options={sessions.map((s) => ({
            name: `${s.attached ? "❯ " : "  "}${s.id} (${s.attached ? "attached" : "detached"})`,
            description: `${s.title || s.first_prompt || "(empty)"} · mode:${s.mode} · ${s.turn_count} turns`,
            value: s.id,
          }))}
          height={Math.min(8, Math.max(2, sessions.length * 2))}
          selectedBackgroundColor={TUI_COLORS.selBg}
          selectedTextColor={TUI_COLORS.selFg}
          onSelect={(_idx, opt) => {
            if (opt?.value) onAttach(String(opt.value))
          }}
        />
      )}
    </box>
  )
}
