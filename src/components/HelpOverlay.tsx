/** @jsxImportSource @opentui/react */
import { TUI_COLORS } from "./theme"

export function HelpOverlay({ visible }: { visible: boolean }) {
  if (!visible) return null
  return (
    <box
      backgroundColor={TUI_COLORS.panel}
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
      <box flexDirection="row" justifyContent="space-between" gap={2} marginBottom={0}>
        <text fg={TUI_COLORS.accent}>Keyboard Shortcuts</text>
        <text fg={TUI_COLORS.dim}>Esc / ? 关闭</text>
      </box>
      <text fg={TUI_COLORS.cyan}>Ctrl+O : 切换 Python 步骤视图 (列表/代码/摘要)</text>
      <text fg={TUI_COLORS.cyan}>Ctrl+T : Expand / collapse Thinking blocks</text>
      <text fg={TUI_COLORS.cyan}>Ctrl+B : Toggle Background Tasks &amp; Subagents</text>
      <text fg={TUI_COLORS.cyan}>Shift+Tab : Cycle Mode (Ask / Auto-Edit / Plan / Auto / Full Access)</text>
      <text fg={TUI_COLORS.cyan}>Shift+Enter / Ctrl+J : New line in prompt</text>
      <text fg={TUI_COLORS.cyan}>↑/↓ / 1-3 : Claude Code 风格权限审批 (v 分栏 · Esc 拒绝)</text>
      <text fg={TUI_COLORS.pink}>! : Enter Shell mode (Backspace / Esc to exit)</text>
      <text fg={TUI_COLORS.dim}>/config /vars /sessions /skills /mcp /refine /compact /clear /reset /tasks /rlm</text>
    </box>
  )
}
