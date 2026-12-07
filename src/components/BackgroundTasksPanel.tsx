/** @jsxImportSource @opentui/react */
import type { SelectRenderable } from "@opentui/core"
import { useRef } from "react"
import type { BackgroundTaskInfo } from "../client/protocol"
import { taskStatusStyle } from "./task-status"
import { TUI_COLORS } from "./theme"

export type BackgroundTaskToast = Pick<BackgroundTaskInfo, "name" | "status" | "summary">

export interface BackgroundTasksPanelProps {
  focused?: boolean
  visible: boolean
  tasks: BackgroundTaskInfo[]
  toast: BackgroundTaskToast | null
  onKill: (taskId: string) => void
}

export function BackgroundTasksPanel({ visible, focused = true, tasks, toast, onKill }: BackgroundTasksPanelProps) {
  const selectRef = useRef<SelectRenderable>(null)
  const toastStyle = toast && taskStatusStyle(toast.status)
  return (
    <box flexDirection="column" flexShrink={0}>
      {toast && toastStyle ? (
        <box
          backgroundColor={toastStyle.bg}
          marginLeft={0}
          marginRight={0}
          marginBottom={0}
          paddingLeft={1}
          paddingRight={1}
        >
          <text fg={toastStyle.fg}>
            {`${toastStyle.glyph} Background task [${toast.name}] ${toast.status}${toast.summary ? `: ${toast.summary}` : ""}`}
          </text>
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
              ref={selectRef}
              focused={focused}
              onKeyDown={(key) => {
                if (!focused || key.name !== "k" || key.ctrl || key.meta || key.shift || key.super) return
                key.preventDefault()
                const id = selectRef.current?.getSelectedOption()?.value
                const task = tasks.find(task => task.id === id)
                if (task?.status === "queued" || task?.status === "running") onKill(task.id)
              }}
              options={tasks.map((t) => ({
                name: `${taskStatusStyle(t.status).glyph} ${t.name} [${t.status}]`,
                description: `${t.cmd} · ${(t.elapsed_ms / 1000).toFixed(1)}s`,
                value: t.id,
              }))}
              height={Math.min(6, Math.max(2, tasks.length * 2))}
              selectedBackgroundColor={TUI_COLORS.selBg}
              selectedTextColor={TUI_COLORS.selFg}
            />
          )}
        </box>
      ) : null}
    </box>
  )
}
