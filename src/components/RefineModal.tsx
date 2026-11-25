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
      border
      borderStyle="rounded"
      borderColor={TUI_COLORS.purple}
      title="/refine · Continual Harness Proposals"
      bottomTitle="[y] Apply first proposal · [Esc] close"
      bottomTitleAlignment="right"
      marginLeft={1}
      marginRight={1}
      marginBottom={1}
      paddingLeft={1}
      paddingRight={1}
      flexDirection="column"
      flexShrink={0}
    >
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
