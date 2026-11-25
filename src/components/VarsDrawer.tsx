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
      border
      borderStyle="rounded"
      borderColor={TUI_COLORS.purple}
      title={`/vars (py3.12 · ${vars.length} vars)`}
      bottomTitle="[Esc close]"
      bottomTitleAlignment="right"
      width={compact ? "100%" : 36}
      maxHeight={compact ? 10 : undefined}
      paddingLeft={1}
      paddingRight={1}
      flexDirection="column"
      flexShrink={0}
    >
      <scrollbox flexGrow={1}>
        {vars.length === 0 ? (
          <text fg={TUI_COLORS.dim}>No user variables defined yet. Run `!x = 123` to create one.</text>
        ) : (
          vars.map((v) => (
            <box key={v.name} flexDirection="column" marginBottom={1}>
              <text fg={TUI_COLORS.cyan}>{`${v.name} : ${v.type} (${v.size})`}</text>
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
