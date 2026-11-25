/** @jsxImportSource @opentui/react */
import { TUI_COLORS } from "./theme"

export function HelpOverlay({ visible }: { visible: boolean }) {
  if (!visible) return null
  return (
    <box
      border
      borderStyle="rounded"
      borderColor={TUI_COLORS.accent}
      title="Keyboard Shortcuts"
      bottomTitle="[Esc / ? close]"
      bottomTitleAlignment="right"
      backgroundColor={TUI_COLORS.surface}
      padding={1}
      margin={2}
      flexDirection="column"
      flexShrink={0}
    >
      <text fg={TUI_COLORS.cyan}>Ctrl+O : Fold / expand python_repl cells</text>
      <text fg={TUI_COLORS.cyan}>Ctrl+T : Expand / collapse Thinking blocks</text>
      <text fg={TUI_COLORS.cyan}>Ctrl+B : Toggle Background Tasks &amp; Subagents</text>
      <text fg={TUI_COLORS.cyan}>Shift+Tab : Cycle Mode (Ask / Auto-Edit / Plan)</text>
      <text fg={TUI_COLORS.cyan}>Shift+Enter / Ctrl+J : New line in prompt</text>
      <text fg={TUI_COLORS.cyan}>y / a / n : Approve / Always / Reject Diff edits</text>
      <text fg={TUI_COLORS.cyan}>r / x : Run / Skip Shell commands</text>
      <text fg={TUI_COLORS.cyan}>!code : Direct PTC Python execution shortcut</text>
      <text fg={TUI_COLORS.cyan}>/config /vars /sessions /refine /compact /clear /reset /tasks /rlm</text>
    </box>
  )
}
