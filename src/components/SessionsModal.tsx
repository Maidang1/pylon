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
      border
      borderStyle="rounded"
      borderColor={TUI_COLORS.green}
      title="Daemon Sessions (/sessions) · ~/.zig-agent/agentd.sock"
      bottomTitle="[Enter] attach · [c] new session · [Esc] close"
      bottomTitleAlignment="right"
      marginLeft={1}
      marginRight={1}
      marginBottom={1}
      paddingLeft={1}
      paddingRight={1}
      flexDirection="column"
      flexShrink={0}
    >
      {sessions.length === 0 ? (
        <text fg={TUI_COLORS.dim}>No persisted sessions found.</text>
      ) : (
        <select
          focused
          options={sessions.map((s) => ({
            name: `${s.attached ? "❯ " : "  "}${s.id} (${s.attached ? "attached" : "detached"})`,
            description: `${s.title} · mode:${s.mode} · ${s.event_count} events`,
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
