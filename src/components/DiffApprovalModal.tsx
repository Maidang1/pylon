/** @jsxImportSource @opentui/react */
import { useTerminalDimensions } from "@opentui/react"
import { type ReactNode, useMemo } from "react"
import type { SyntaxStyle } from "@opentui/core"
import type { McpTrustRequest, PendingApproval } from "../client/protocol"
import { onLeftClick } from "./mouse"
import { TUI_COLORS } from "./theme"

export interface DiffApprovalModalProps {
  queue: PendingApproval[]
  diffView: "unified" | "split"
  selectedChoice?: 0 | 1 | 2
  cellExpanded?: boolean
  onTogglePreview?: () => void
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

export function isMcpApproval(kind: string): boolean {
  return kind === "mcp.call"
}

export function isReadApproval(item: PendingApproval): boolean {
  return !isShellApproval(item.kind) && !isCellApproval(item.kind) && !isMcpApproval(item.kind) && item.diff.length === 0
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
    !isMcpApproval(item.kind) &&
    !isReadApproval(item) &&
    (item.outside_workspace || item.escalate)
  )
}

export function getApprovalOptionCount(item: PendingApproval): number {
  return isReadApproval(item) || isAutoFallbackApproval(item) || isRestrictedWriteApproval(item) ? 2 : 3
}

const PREVIEW_CONTENT_OPTIONS = { paddingX: 1 }
const MCP_PREVIEW_LINES = 14

function ApprovalPreview({ text, children }: { text: string; children: ReactNode }) {
  const { width, height } = useTerminalDimensions()
  const maxRows = Math.max(2, height - 11)
  const columns = Math.max(1, width - 5) // Outer and inner insets, plus the scrollbar.
  const rows = useMemo(() => Bun.wrapAnsi(text, columns, { hard: true }).split("\n").length, [text, columns])
  if (rows <= maxRows) return <box flexDirection="column" paddingX={1}>{children}</box>
  return (
    <scrollbox focusable={false} height={maxRows} contentOptions={PREVIEW_CONTENT_OPTIONS}>
      {children}
    </scrollbox>
  )
}

export function DiffApprovalModal({
  queue,
  diffView,
  selectedChoice = 0,
  cellExpanded = false,
  onTogglePreview,
  rejectMode,
  rejectReason,
  syntaxStyle,
}: DiffApprovalModalProps) {
  const current = queue[0]
  if (!current) return null

  const isShell = isShellApproval(current.kind)
  const isCell = isCellApproval(current.kind)
  const isMcp = isMcpApproval(current.kind)
  const isAutoFallback = isAutoFallbackApproval(current)
  const isRead = isReadApproval(current)
  const isRestrictedWrite = isRestrictedWriteApproval(current)

  const options = isAutoFallback
    ? [
        "允许本次并恢复自动审查",
        "拒绝，并告诉 pylon 怎么改",
      ]
    : isMcp
      ? [
          "允许本次调用",
          "本会话始终允许此 MCP 工具",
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

  const mcpTarget = `${current.mcp_server || "mcp"}.${current.mcp_tool || "call"}`
  const baseQuestion = isMcp
    ? `是否允许调用 MCP 工具 ${mcpTarget}？（服务器进程在 OS 沙箱之外运行）`
    : isCell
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

  const baseTitle = isMcp
    ? "MCP call · 沙箱外"
    : isCell
      ? "Python cell"
      : isShell
        ? current.escalate
          ? "Bash command · 沙箱外"
          : "Bash command"
        : isRead
          ? "Read file"
          : "Edit file"
  const title = isAutoFallback ? `${baseTitle} · 自动审查降级` : baseTitle
  const titleColor = isMcp
    ? TUI_COLORS.cyan
    : isCell
      ? TUI_COLORS.purple
      : isShell
        ? (current.escalate ? TUI_COLORS.red : TUI_COLORS.cyan)
        : TUI_COLORS.amber
  const cellLines = isCell ? current.command.split("\n") : []
  const hasMoreCellLines = isCell && cellLines.length > 12
  const mcpLarge = isMcp && (Buffer.byteLength(current.command, "utf8") > 16 * 1024 || current.command.split("\n").length > MCP_PREVIEW_LINES)
  const expandable = hasMoreCellLines || mcpLarge
  const onPreviewMouseUp = onLeftClick(expandable ? onTogglePreview : undefined)
  const cellPreview = hasMoreCellLines
    ? [...cellLines.slice(0, 12), `… (${cellLines.length - 12} more lines · 按 e 展开全文)`]
    : cellLines
  const mcpPreviewText = mcpLarge
    ? `${current.command.slice(0, 1200).split("\n", MCP_PREVIEW_LINES).join("\n")}\n… (参数较长 · 按 e 展开全文)`
    : current.command
  const description = current.mcp_description ? `工具描述 (由 MCP 服务器提供，不构成用户授权): ${current.mcp_description}` : ""
  const reason = current.justification ? `理由: ${current.justification}` : ""
  let previewText = current.diff
  let preview: ReactNode
  if (isMcp) {
    const command = cellExpanded ? current.command : mcpPreviewText
    previewText = [description, command].filter(Boolean).join("\n")
    preview = <>
      {description && <text fg={TUI_COLORS.dim} wrapMode="word" onMouseUp={onPreviewMouseUp}>{description}</text>}
      <text fg={cellExpanded ? TUI_COLORS.fg : TUI_COLORS.cyan} wrapMode="word" onMouseUp={onPreviewMouseUp}>{command}</text>
    </>
  } else if (isCell) {
    previewText = cellExpanded ? current.command : cellPreview.join("\n")
    preview = <text fg={TUI_COLORS.fg} wrapMode="word" onMouseUp={onPreviewMouseUp}>{previewText}</text>
  } else if (isShell) {
    const command = `$ ${current.command}`
    previewText = [command, reason].filter(Boolean).join("\n")
    preview = <>
      <text fg={TUI_COLORS.cyan} wrapMode="word">{command}</text>
      {reason && <text fg={TUI_COLORS.muted} wrapMode="word">{reason}</text>}
    </>
  } else if (isRead) {
    previewText = `Read ${current.path}`
    preview = <text fg={TUI_COLORS.amber} wrapMode="word">{previewText}</text>
  } else {
    preview = <diff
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
  }
  const isProtectedGit = !current.outside_workspace && !isShell && !isCell && !isMcp && !isRead && current.escalate

  return (
    <box
      border={["top"]}
      borderColor={TUI_COLORS.dimBorder}
      paddingLeft={1}
      paddingRight={1}
      paddingTop={0}
      paddingBottom={0}
      flexDirection="column"
      flexShrink={0}
    >
      {/* Header row */}
      <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0} onMouseUp={onPreviewMouseUp}>
        <box flexDirection="row" gap={1} minWidth={0} flexShrink={1}>
          <text fg={titleColor} flexShrink={0}>
            {expandable ? `${cellExpanded ? "▾" : "▸"} ${title}` : title}
          </text>
          {isMcp ? (
            <text fg={TUI_COLORS.fgBright} wrapMode="none">
              {mcpTarget}
            </text>
          ) : !isShell && !isCell ? (
            <text fg={TUI_COLORS.fg} wrapMode="none">
              {current.path}
            </text>
          ) : null}
          <text fg={TUI_COLORS.dim} flexShrink={0}>{`[1/${queue.length}]`}</text>
          {isMcp ? (
            <text fg={TUI_COLORS.amber} flexShrink={0}>· OUTSIDE SANDBOX (MCP server)</text>
          ) : current.outside_workspace ? (
            <text fg={TUI_COLORS.red} flexShrink={0}>· OUTSIDE WORKSPACE</text>
          ) : isProtectedGit ? (
            <text fg={TUI_COLORS.red} flexShrink={0}>· PROTECTED (.git)</text>
          ) : null}
        </box>

        <text fg={TUI_COLORS.dim} flexShrink={0}>
          {isShell
            ? `cwd: ${current.path || "."}`
            : isRead || isCell || isMcp
              ? ""
              : `v ${diffView === "unified" ? "切换分栏" : "切换单栏"}`}
        </text>
      </box>

      {/* Preview block */}
      <ApprovalPreview key={current.call_id} text={previewText}>
        {preview}
      </ApprovalPreview>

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
            : `↑/↓ 选择 · Enter 确认 · 1-${options.length} 快捷选择 · Esc 拒绝${current.diff.length > 0 ? " · v 分栏" : ""}${expandable ? (cellExpanded ? " · e 收起" : " · e 展开全文") : ""}`}
        </text>
      </box>
    </box>
  )
}

export interface McpTrustModalProps {
  queue: McpTrustRequest[]
  selectedChoice?: 0 | 1
}

export function McpTrustModal({ queue, selectedChoice = 0 }: McpTrustModalProps) {
  const current = queue[0]
  if (!current) return null

  const options = [
    "信任并启动此项目服务器（保存到 ~/.pylon/config.json）",
    "拒绝启用",
  ]
  const activeIdx = Math.min(selectedChoice, options.length - 1)
  const target = current.transport === "http" ? (current.url || "") : (current.command || "")
  const trustMessage = `工作区 .mcp.json 请求启动 ${current.transport} MCP 服务器（在 OS 沙箱外执行）：`

  return (
    <box
      border={["top"]}
      borderColor={TUI_COLORS.dimBorder}
      paddingLeft={1}
      paddingRight={1}
      paddingTop={0}
      paddingBottom={0}
      flexDirection="column"
      flexShrink={0}
    >
      <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0}>
        <box flexDirection="row" gap={1} minWidth={0} flexShrink={1}>
          <text fg={TUI_COLORS.amber} flexShrink={0}>Project MCP Server Approval (.mcp.json)</text>
          <text fg={TUI_COLORS.fgBright} wrapMode="none">{current.server}</text>
          <text fg={TUI_COLORS.dim} flexShrink={0}>{`[1/${queue.length}]`}</text>
        </box>
        <text fg={TUI_COLORS.red} flexShrink={0}>OUTSIDE SANDBOX</text>
      </box>

      <ApprovalPreview key={current.server} text={`${trustMessage}\n${target}`}>
        <text fg={TUI_COLORS.dim} wrapMode="word">
          {trustMessage}
        </text>
        <text fg={TUI_COLORS.cyan} wrapMode="word">{target || "(empty command/url)"}</text>
      </ApprovalPreview>

      <box marginTop={1} flexShrink={0}>
        <text fg={TUI_COLORS.fgBright}>{`是否信任并连接项目 MCP 服务器 "${current.server}"？`}</text>
      </box>

      <box flexDirection="column" marginTop={0} flexShrink={0}>
        {options.map((label, idx) => {
          const isSelected = idx === activeIdx
          return (
            <box
              key={`trust-opt-${idx}`}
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

      <box marginTop={0} flexShrink={0}>
        <text fg={TUI_COLORS.dim}>↑/↓ 选择 · Enter 确认 · 1-2 快捷选择 · Esc 拒绝</text>
      </box>
    </box>
  )
}
