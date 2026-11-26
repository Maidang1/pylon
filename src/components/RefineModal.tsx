/** @jsxImportSource @opentui/react */
import type { SyntaxStyle } from "@opentui/core"
import type { RefineProposal } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface RefineModalProps {
  visible: boolean
  proposals: RefineProposal[]
  syntaxStyle: SyntaxStyle
  onApply: (proposal: RefineProposal) => void
}

export function RefineModal({ visible, proposals, syntaxStyle }: RefineModalProps) {
  if (!visible) return null

  const current = proposals[0]
  return (
    <box
      border={["top"]}
      borderColor={TUI_COLORS.dimBorder}
      backgroundColor={TUI_COLORS.dock}
      paddingLeft={1}
      paddingRight={1}
      paddingTop={0}
      paddingBottom={0}
      flexDirection="column"
      flexShrink={0}
    >
      <box flexDirection="row" justifyContent="space-between" gap={2} marginBottom={0} flexShrink={0}>
        <text fg={TUI_COLORS.purple}>/refine · Continual Harness Proposals</text>
        <text fg={TUI_COLORS.dim}>y 应用第一项 · Esc 关闭</text>
      </box>

      {!current ? (
        <text fg={TUI_COLORS.dim}>All /refine proposals handled.</text>
      ) : (
        <box flexDirection="column">
          <text fg={TUI_COLORS.purple}>{`[${current.kind}] ${current.target} (${proposals.length} remaining)`}</text>
          <text fg={TUI_COLORS.dim}>{current.reason}</text>
          <diff
            diff={`--- a/${current.target}\n+++ b/${current.target}\n@@ -1 +1 @@\n${current.diff}`}
            view="unified"
            showLineNumbers
            syntaxStyle={syntaxStyle}
            addedBg={TUI_COLORS.greenBg}
            removedBg={TUI_COLORS.redBg}
            addedSignColor={TUI_COLORS.green}
            removedSignColor={TUI_COLORS.red}
            height={Math.min(8, current.diff.split("\n").length + 3)}
          />
        </box>
      )}
    </box>
  )
}
