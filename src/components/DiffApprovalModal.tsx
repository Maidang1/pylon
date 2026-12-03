/** @jsxImportSource @opentui/react */
import type { SyntaxStyle } from "@opentui/core"
import type { PendingApproval } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface DiffApprovalModalProps {
  queue: PendingApproval[]
  diffView: "unified" | "split"
  selectedChoice?: 0 | 1 | 2
  cellExpanded?: boolean
  rejectMode: boolean
  rejectReason: string
  syntaxStyle: SyntaxStyle
}

export function isShellApproval(kind: string): boolean {
  return kind === "sh.run" || kind === "sh.bg"
}

/** A Python cell that would run outside the sandbox. */
export function isCellApproval(kind: string): boolean {
  return kind === "ptc.exec"
}

export function isReadApproval(item: PendingApproval): boolean {
  return !isShellApproval(item.kind) && !isCellApproval(item.kind) && item.diff.length === 0
}

/** Auto mode asked the user because the reviewer gave no decision. */
export function isAutoFallbackApproval(item: PendingApproval): boolean {
  return Boolean(item.review_fallback)
}

/** Write targets outside the workspace or protected `.git` (cannot be auto-allowed via Auto-Edit). */
export function isRestrictedWriteApproval(item: PendingApproval): boolean {
  return (
    !isShellApproval(item.kind) &&
    !isCellApproval(item.kind) &&
    !isReadApproval(item) &&
    (item.outside_workspace || item.escalate)
  )
}

export function getApprovalOptionCount(item: PendingApproval): number {
  return isReadApproval(item) || isAutoFallbackApproval(item) || isRestrictedWriteApproval(item) ? 2 : 3
}

export function DiffApprovalModal({
  queue,
  diffView,
  selectedChoice = 0,
  cellExpanded = false,
  rejectMode,
  rejectReason,
  syntaxStyle,
}: DiffApprovalModalProps) {
  const current = queue[0]
  if (!current) return null

  const isShell = isShellApproval(current.kind)
  const isCell = isCellApproval(current.kind)
  const isAutoFallback = isAutoFallbackApproval(current)
  const isRead = isReadApproval(current)
  const isRestrictedWrite = isRestrictedWriteApproval(current)

  const options = isAutoFallback
    ? [
        "允许本次并恢复自动审查",
        "拒绝，并告诉 pylon 怎么改",
      ]
    : isCell
    ? [
        "运行此 Python 单元",
        "本会话不再询问 Python 单元",
        "拒绝，并告诉 pylon 怎么改",
      ]
    : isShell
      ? [
          current.escalate ? "允许在沙箱外运行一次" : "允许运行一次",
          "始终允许此精确命令",
          "拒绝，并告诉 pylon 怎么改",
        ]
      : isRead
        ? [
            "允许本次读取",
            "拒绝，并告诉 pylon 怎么改",
          ]
        : isRestrictedWrite
          ? [
              "允许本次修改",
              "拒绝，并告诉 pylon 怎么改",
            ]
          : [
              "允许本次修改",
              "本会话自动允许编辑工作区文件 (Shift+Tab)",
              "拒绝，并告诉 pylon 怎么改",
            ]

  const rejectIndex = options.length - 1
  const activeIdx = rejectMode ? rejectIndex : Math.min(selectedChoice, options.length - 1)

  const baseQuestion = isCell
    ? isAutoFallback
      ? "是否运行此 Python 单元？"
      : "没有沙箱保护，是否运行此 Python 单元？"
    : isShell
      ? current.escalate
        ? "是否允许此命令在沙箱外运行？"
        : "是否允许运行此命令？"
      : isRead
        ? `是否允许读取 ${current.path}？`
        : `是否允许对 ${current.path} 应用此修改？`
  const question = isAutoFallback ? `自动审查未放行，${baseQuestion}` : baseQuestion

  const baseTitle = isCell
    ? "Python cell"
    : isShell
      ? current.escalate
        ? "Bash command · 沙箱外"
        : "Bash command"
      : isRead
        ? "Read file"
        : "Edit file"
  const title = isAutoFallback ? `${baseTitle} · 自动审查降级` : baseTitle
  const titleColor = isCell ? TUI_COLORS.purple : isShell ? (current.escalate ? TUI_COLORS.red : TUI_COLORS.cyan) : TUI_COLORS.amber
  const cellLines = isCell ? current.command.split("\n") : []
  const hasMoreCellLines = isCell && cellLines.length > 12
  const cellPreview = hasMoreCellLines
    ? [...cellLines.slice(0, 12), `… (${cellLines.length - 12} more lines · 按 e 展开全文)`]
    : cellLines
  const isProtectedGit = !current.outside_workspace && !isShell && !isCell && !isRead && current.escalate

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
          <text fg={titleColor} flexShrink={0}>
            {title}
          </text>
          {!isShell && !isCell ? (
            <text fg={TUI_COLORS.fg} wrapMode="none">
              {current.path}
            </text>
          ) : null}
          <text fg={TUI_COLORS.dim} flexShrink={0}>{`[1/${queue.length}]`}</text>
          {current.outside_workspace ? (
            <text fg={TUI_COLORS.red} flexShrink={0}>· OUTSIDE WORKSPACE</text>
          ) : isProtectedGit ? (
            <text fg={TUI_COLORS.red} flexShrink={0}>· PROTECTED (.git)</text>
          ) : null}
        </box>

        <text fg={TUI_COLORS.dim} flexShrink={0}>
          {isShell
            ? `cwd: ${current.path || "."}`
            : isRead || isCell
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
        {isCell ? (
          hasMoreCellLines && cellExpanded ? (
            <scrollbox focusable={false} height={Math.min(20, cellLines.length)}>
              <text fg={TUI_COLORS.fg} wrapMode="word">{current.command}</text>
            </scrollbox>
          ) : (
            <text fg={TUI_COLORS.fg} wrapMode="word">{cellPreview.join("\n")}</text>
          )
        ) : isShell ? (
          <box flexDirection="column" flexShrink={0}>
            <text fg={TUI_COLORS.cyan} wrapMode="word">{`$ ${current.command}`}</text>
            {current.justification ? (
              <text fg={TUI_COLORS.muted} wrapMode="word">{`理由: ${current.justification}`}</text>
            ) : null}
          </box>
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
            : `↑/↓ 选择 · Enter 确认 · 1-${options.length} 快捷选择 · Esc 拒绝${current.diff.length > 0 ? " · v 分栏" : ""}${hasMoreCellLines ? (cellExpanded ? " · e 收起" : " · e 展开全文") : ""}`}
        </text>
      </box>
    </box>
  )
}
