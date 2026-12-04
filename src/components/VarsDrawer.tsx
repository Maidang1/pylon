/** @jsxImportSource @opentui/react */
import type { PyVarInfo } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface VarsDrawerProps {
  visible: boolean
  vars: PyVarInfo[]
  compact: boolean
}

export function VarsDrawer({ visible, vars, compact }: VarsDrawerProps) {
  if (!visible) return null

  return (
    <box
      width={compact ? "100%" : 30}
      height={compact ? Math.min(9, vars.length ? 1 + vars.length * 3 : 3) : undefined}
      maxHeight={compact ? "45%" : undefined}
      paddingTop={compact ? 0 : 1}
      paddingX={1}
      flexDirection="column"
      flexShrink={0}
    >
      <box flexDirection="row" justifyContent="space-between" gap={2} marginBottom={1} flexShrink={0}>
        <text fg={TUI_COLORS.purple}>{`Python · ${vars.length} 变量`}</text>
        <text fg={TUI_COLORS.dim}>Esc 关闭</text>
      </box>

      <scrollbox focusable={false} flexGrow={1} minHeight={0}>
        {vars.length === 0 ? (
          <text fg={TUI_COLORS.dim} wrapMode="word">
            暂无 Python 变量。
          </text>
        ) : (
          vars.map((v) => (
            <box key={v.name} flexDirection="column" marginBottom={1}>
              <box flexDirection="row" justifyContent="space-between" flexWrap="wrap" gap={1}>
                <text fg={TUI_COLORS.cyan}>{v.name}</text>
                <text fg={TUI_COLORS.dim}>{`${v.type} · ${v.size}`}</text>
              </box>
              <text fg={TUI_COLORS.dim} wrapMode="char">
                {v.preview}
              </text>
            </box>
          ))
        )}
      </scrollbox>
    </box>
  )
}
