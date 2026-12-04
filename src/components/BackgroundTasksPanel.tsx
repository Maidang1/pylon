/** @jsxImportSource @opentui/react */
import type { BackgroundTaskInfo } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface BackgroundTasksPanelProps {
  focused?: boolean
  visible: boolean
  tasks: BackgroundTaskInfo[]
  toast: string | null
  onKill: (taskId: string) => void
}

export function BackgroundTasksPanel({ visible, focused = true, tasks, toast, onKill }: BackgroundTasksPanelProps) {
  return (
    <box flexDirection="column" flexShrink={0}>
      {toast ? (
        <box
          backgroundColor={TUI_COLORS.greenBg}
          marginLeft={0}
          marginRight={0}
          marginBottom={0}
          paddingLeft={1}
          paddingRight={1}
        >
          <text fg={TUI_COLORS.green}>{`✓ ${toast}`}</text>
        </box>
      ) : null}

      {visible ? (
        <box
          marginLeft={0}
          marginRight={0}
          marginBottom={0}
          paddingLeft={1}
          paddingRight={1}
          paddingTop={0}
          paddingBottom={0}
          flexDirection="column"
        >
          <box flexDirection="row" justifyContent="space-between" gap={2} marginBottom={0}>
            <text fg={TUI_COLORS.cyan}>后台任务 (Ctrl+B)</text>
            <text fg={TUI_COLORS.dim}>k 终止 · Esc 关闭</text>
          </box>

          {tasks.length === 0 ? (
            <text fg={TUI_COLORS.dim}>No background tasks running.</text>
          ) : (
            <select
              backgroundColor="transparent"
              focusedBackgroundColor="transparent"
              focused={focused}
              keyBindings={[{ name: "k", action: "select-current" }]}
              options={tasks.map((t) => ({
                name: `${t.status === "running" ? "●" : "✓"} ${t.name} [${t.status}]`,
                description: `${t.cmd} · ${(t.elapsed_ms / 1000).toFixed(1)}s`,
                value: t.id,
              }))}
              height={Math.min(6, Math.max(2, tasks.length * 2))}
              selectedBackgroundColor={TUI_COLORS.selBg}
              selectedTextColor={TUI_COLORS.selFg}
              onSelect={(_idx, opt) => {
                const task = tasks.find((t) => t.id === opt?.value)
                if (task?.status === "queued" || task?.status === "running") onKill(task.id)
              }}
            />
          )}
        </box>
      ) : null}
    </box>
  )
}
