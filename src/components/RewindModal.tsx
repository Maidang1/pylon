/** @jsxImportSource @opentui/react */
import type { TurnInfo } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface RewindModalProps {
  visible: boolean
  turns: TurnInfo[]
  restoreFiles: boolean
  onRewind: (turnId: number) => void
}

/** Turns on the current path, newest first; Enter undoes back to before the chosen turn. */
export function RewindModal({ visible, turns, restoreFiles, onRewind }: RewindModalProps) {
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
        <text fg={TUI_COLORS.green}>Rewind (/rewind)</text>
        <text fg={TUI_COLORS.dim}>
          Enter 回到该轮之前 · f 恢复文件：{restoreFiles ? "开" : "关"} · Esc 关闭
        </text>
      </box>

      {turns.length === 0 ? (
        <text fg={TUI_COLORS.dim}>No turns to rewind yet.</text>
      ) : (
        <select
          backgroundColor="transparent"
          focusedBackgroundColor="transparent"
          focused
          options={turns.map((t) => ({
            name: `#${t.id} ${t.label || "(empty)"}`,
            description: `${t.has_files ? "files" : "no file snapshot"} · ${t.has_kernel ? "kernel snapshot" : "no kernel snapshot"}`,
            value: t.id,
          }))}
          height={Math.min(10, Math.max(2, turns.length * 2))}
          selectedBackgroundColor={TUI_COLORS.selBg}
          selectedTextColor={TUI_COLORS.selFg}
          onSelect={(_idx, opt) => {
            if (opt?.value) onRewind(Number(opt.value))
          }}
        />
      )}
    </box>
  )
}
