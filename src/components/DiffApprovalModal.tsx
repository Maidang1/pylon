/** @jsxImportSource @opentui/react */
import type { SyntaxStyle } from "@opentui/core"
import type { PendingApproval } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface DiffApprovalModalProps {
  queue: PendingApproval[]
  diffView: "unified" | "split"
  selectedChoice?: 0 | 1 | 2
  rejectMode: boolean
  rejectReason: string
  syntaxStyle: SyntaxStyle
}

export function isShellApproval(kind: string): boolean {
  return kind === "sh.run" || kind === "sh.bg"
}

export function getApprovalOptionCount(item: PendingApproval): number {
  const isShell = isShellApproval(item.kind)
  const isRead = !isShell && item.diff.length === 0
  return isRead ? 2 : 3
}

export function DiffApprovalModal({
  queue,
  diffView,
  selectedChoice = 0,
  rejectMode,
  rejectReason,
  syntaxStyle,
}: DiffApprovalModalProps) {
  const current = queue[0]
  if (!current) return null

  const isShell = isShellApproval(current.kind)
  const isRead = !isShell && current.diff.length === 0

  const options = isShell
    ? [
        "允许运行一次",
        "始终允许此精确命令",
        "拒绝，并告诉 pylon 怎么改",
      ]
    : isRead
      ? [
          "允许本次读取",
          "拒绝，并告诉 pylon 怎么改",
        ]
      : [
          "允许本次修改",
          "本会话自动允许编辑工作区文件 (Shift+Tab)",
          "拒绝，并告诉 pylon 怎么改",
        ]

  const rejectIndex = options.length - 1
  const activeIdx = rejectMode ? rejectIndex : Math.min(selectedChoice, options.length - 1)

  const question = isShell
    ? "是否允许运行此命令？"
    : isRead
      ? `是否允许读取 ${current.path}？`
      : `是否允许对 ${current.path} 应用此修改？`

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
      {/* Header row */}
      <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0}>
        <box flexDirection="row" gap={1} minWidth={0} flexShrink={1}>
          <text fg={isShell ? TUI_COLORS.cyan : TUI_COLORS.amber} flexShrink={0}>
            {isShell ? "Bash command" : isRead ? "Read file" : "Edit file"}
          </text>
          {!isShell ? (
            <text fg={TUI_COLORS.fg} wrapMode="none">
              {current.path}
            </text>
          ) : null}
          <text fg={TUI_COLORS.dim} flexShrink={0}>{`[1/${queue.length}]`}</text>
          {current.outside_workspace ? (
            <text fg={TUI_COLORS.red} flexShrink={0}>· OUTSIDE WORKSPACE</text>
          ) : null}
        </box>

        <text fg={TUI_COLORS.dim} flexShrink={0}>
          {isShell
            ? `cwd: ${current.path || "."}`
            : isRead
              ? ""
              : `v ${diffView === "unified" ? "切换分栏" : "切换单栏"}`}
        </text>
      </box>

      {/* Preview block */}
      <box
        backgroundColor={TUI_COLORS.bg}
        paddingLeft={1}
        paddingRight={1}
        marginTop={0}
        flexDirection="column"
        flexShrink={0}
      >
        {isShell ? (
          <text fg={TUI_COLORS.cyan} wrapMode="word">{`$ ${current.command}`}</text>
        ) : isRead ? (
          <text fg={TUI_COLORS.amber} wrapMode="word">{`Read ${current.path}`}</text>
        ) : (
          <diff
            diff={current.diff}
            view={diffView}
            showLineNumbers
            syntaxStyle={syntaxStyle}
            addedBg={TUI_COLORS.greenBg}
            removedBg={TUI_COLORS.redBg}
            addedSignColor={TUI_COLORS.green}
            removedSignColor={TUI_COLORS.red}
            height={Math.min(10, Math.max(4, current.diff.split("\n").length + 1))}
          />
        )}
      </box>

      {/* Question */}
      <box marginTop={1} flexShrink={0}>
        <text fg={TUI_COLORS.fgBright}>{question}</text>
      </box>

      {/* Claude Code-style vertical numbered selector */}
      <box flexDirection="column" marginTop={0} flexShrink={0}>
        {options.map((label, idx) => {
          const isSelected = idx === activeIdx
          if (rejectMode && idx === rejectIndex) {
            return (
              <box
                key={`opt-${idx}`}
                backgroundColor={TUI_COLORS.hl}
                paddingLeft={1}
                paddingRight={1}
                flexShrink={0}
              >
                <text fg={TUI_COLORS.fgBright} wrapMode="word">
                  {`❯ ${rejectIndex + 1}. 告诉 pylon 怎么改: ${rejectReason}█`}
                </text>
              </box>
            )
          }

          return (
            <box
              key={`opt-${idx}`}
              backgroundColor={isSelected ? TUI_COLORS.hl : undefined}
              paddingLeft={1}
              paddingRight={1}
              flexDirection="row"
              gap={1}
              flexShrink={0}
            >
              <text fg={isSelected ? TUI_COLORS.accent : TUI_COLORS.dim} flexShrink={0}>
                {isSelected ? `❯ ${idx + 1}.` : `  ${idx + 1}.`}
              </text>
              <text fg={isSelected ? TUI_COLORS.fgBright : TUI_COLORS.fg} wrapMode="word">
                {label}
              </text>
            </box>
          )
        })}
      </box>

      {/* Footer hint */}
      <box marginTop={0} flexShrink={0}>
        <text fg={TUI_COLORS.dim}>
          {rejectMode
            ? "Enter 发送理由 · Esc 返回选项"
            : `↑/↓ 选择 · Enter 确认 · 1-${options.length} 快捷选择 · Esc 拒绝${!isShell && !isRead ? " · v 分栏" : ""}`}
        </text>
      </box>
    </box>
  )
}
