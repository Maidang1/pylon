/** @jsxImportSource @opentui/react */
import { useTerminalDimensions } from "@opentui/react"
import { TUI_COLORS } from "./theme"

const shortcuts = [
  ["Shift+Enter / Ctrl+J", "输入换行"],
  ["↑ / ↓", "首行向上、末行向下浏览本会话输入"],
  ["Ctrl+P / Ctrl+N", "浏览输入历史，向下回到草稿"],
  ["Ctrl+V", "粘贴图片"],
  ["!", "Shell 模式，Esc 退出"],
  ["Shift+Tab", "切换权限模式"],
  ["Esc", "关闭面板或中断当前任务"],
  ["鼠标左键", "点击标题或输出预览，展开该条详情"],
  ["Ctrl+O", "切换 Python 步骤视图"],
  ["Ctrl+T", "展开或收起思考过程"],
  ["Ctrl+B", "后台任务"],
  ["↑/↓ · Enter", "选择并确认审批"],
  ["1–3 / v / Esc", "快捷审批 / 切换分栏 / 拒绝"],
] as const

export function HelpOverlay({ visible }: { visible: boolean }) {
  const { height } = useTerminalDimensions()
  if (!visible) return null
  return (
    <box flexDirection="column" paddingX={1} flexShrink={0}>
      <box flexDirection="row" justifyContent="space-between" gap={2}>
        <text fg={TUI_COLORS.accent}>快捷键</text>
        <text fg={TUI_COLORS.dim}>Esc / ? 关闭</text>
      </box>
      <scrollbox focusable={false} height={Math.max(2, Math.min(shortcuts.length + 2, height - 10))}>
        {shortcuts.map(([key, action]) => (
          <box key={key} flexDirection="row" gap={1} flexShrink={0}>
            <text fg={TUI_COLORS.cyan} width={20}>{key}</text>
            <text flexGrow={1} minWidth={0} wrapMode="word">{action}</text>
          </box>
        ))}
        <text fg={TUI_COLORS.dim} wrapMode="word">/config /models /vars /sessions /skills /mcp /refine /compact /clear /reset /tasks /rlm /goal /loop /schedule</text>
      </scrollbox>
    </box>
  )
}
