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
      backgroundColor={TUI_COLORS.panel}
      width={compact ? "100%" : 30}
      maxHeight={compact ? 10 : undefined}
      marginLeft={0}
      marginRight={0}
      marginBottom={0}
      paddingLeft={1}
      paddingRight={1}
      paddingTop={0}
      paddingBottom={0}
      flexDirection="column"
      flexShrink={0}
    >
      <box flexDirection="row" justifyContent="space-between" gap={2} marginBottom={0} flexShrink={0}>
        <text fg={TUI_COLORS.purple}>{`py3.12 · ${vars.length} vars`}</text>
        <text fg={TUI_COLORS.dim}>Esc 关闭</text>
      </box>

      <scrollbox focusable={false} flexGrow={1}>
        {vars.length === 0 ? (
          <text fg={TUI_COLORS.dim} wrapMode="word">
            No user variables defined yet. Run `!x = 123` to create one.
          </text>
        ) : (
          vars.map((v) => (
            <box key={v.name} flexDirection="column" marginBottom={1}>
              <box flexDirection="row" justifyContent="space-between" gap={1}>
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
