/** @jsxImportSource @opentui/react */
import type { BackgroundTaskInfo } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface BackgroundTasksPanelProps {
  visible: boolean
  tasks: BackgroundTaskInfo[]
  toast: string | null
  onKill: (taskId: string) => void
}

export function BackgroundTasksPanel({ visible, tasks, toast, onKill }: BackgroundTasksPanelProps) {
  return (
    <box flexDirection="column" flexShrink={0}>
      {toast ? (
        <box
          border
          borderStyle="rounded"
          borderColor={TUI_COLORS.green}
          marginLeft={1}
          marginRight={1}
          marginBottom={1}
          paddingLeft={1}
          paddingRight={1}
        >
          <text fg={TUI_COLORS.green}>{`✓ ${toast}`}</text>
        </box>
      ) : null}

      {visible ? (
        <box
          border
          borderStyle="rounded"
          borderColor={TUI_COLORS.cyan}
          title="Background Tasks & Subagents (Ctrl+B)"
          bottomTitle="[k] kill selected · [Esc] close"
          bottomTitleAlignment="right"
          marginLeft={1}
          marginRight={1}
          marginBottom={1}
          paddingLeft={1}
          paddingRight={1}
          flexDirection="column"
        >
          {tasks.length === 0 ? (
            <text fg={TUI_COLORS.dim}>No background tasks running.</text>
          ) : (
            <select
              options={tasks.map((t) => ({
                name: `${t.status === "running" ? "●" : "✓"} ${t.name} [${t.status}]`,
                description: `${t.cmd} · ${(t.elapsed_ms / 1000).toFixed(1)}s`,
                value: t.id,
              }))}
              height={Math.min(6, Math.max(2, tasks.length * 2))}
              selectedBackgroundColor={TUI_COLORS.selBg}
              selectedTextColor={TUI_COLORS.selFg}
              onSelect={(_idx, opt) => {
                if (opt?.value) onKill(String(opt.value))
              }}
            />
          )}
        </box>
      ) : null}
    </box>
  )
}
