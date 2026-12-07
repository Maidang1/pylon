/** @jsxImportSource @opentui/react */
import { useState } from "react"
import type { BackgroundTaskInfo, RlmNode } from "../client/protocol"
import { taskStatusStyle } from "./task-status"
import { TUI_COLORS } from "./theme"

export interface SubagentPanelProps {
  focused?: boolean
  nodes: RlmNode[]
  bgTasks: BackgroundTaskInfo[]
  selectedId: string | null
  onSelect: (id: string | null) => void
  onKillBg: (id: string) => void
  onClose: () => void
}

function treeOptions(nodes: RlmNode[]) {
  const children = new Map<string, RlmNode[]>(nodes.map(node => [node.session_id, []]))
  const roots: RlmNode[] = []
  for (const node of nodes) {
    const siblings = children.get(node.parent_session_id) ?? roots
    siblings.push(node)
  }

  const options: Array<{ name: string; description: string; value: string }> = []
  function visit(node: RlmNode, depth: number) {
    options.push({
      name: `${"  ".repeat(depth)}${taskStatusStyle(node.status).glyph} ${node.name} (${node.status} · ${node.duration} · ${node.tokens})`,
      description: node.task,
      value: node.id,
    })
    for (const child of children.get(node.session_id) ?? []) visit(child, depth + 1)
  }
  for (const root of roots) visit(root, 0)
  return options
}

export function SubagentPanel({
  focused = true,
  nodes,
  bgTasks,
  selectedId,
  onSelect,
}: SubagentPanelProps) {
  const [highlightedId, setHighlightedId] = useState<string | null>(null)
  const selected = selectedId ? nodes.find((n) => n.id === selectedId) : undefined

  if (selected) {
    return (
      <box
        paddingLeft={1}
        paddingRight={1}
        paddingTop={0}
        flexDirection="column"
        flexGrow={1}
      >
        <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0}>
          <text fg={TUI_COLORS.cyan}>{`Subagent: ${selected.name}`}</text>
          <text fg={TUI_COLORS.dim}>↑/↓ 滚动 · Esc 返回</text>
        </box>
        <text fg={TUI_COLORS.dim}>{`${selected.task} (${selected.duration} · ${selected.tokens})`}</text>
        <scrollbox
          focusable={focused}
          focused={focused}
          flexGrow={1}
          marginTop={1}
          paddingLeft={1}
          paddingRight={1}
          paddingTop={0}
        >
          {[...selected.logs, ...(selected.result ? [`result: ${selected.result}`] : [])].map((line, i) => (
            <text key={`${selected.id}-${i}`} wrapMode="word">
              {line}
            </text>
          ))}
        </scrollbox>
      </box>
    )
  }

  const options = treeOptions(nodes)
  return (
    <box
      paddingLeft={1}
      paddingRight={1}
      paddingTop={0}
      flexDirection="column"
      flexGrow={1}
    >
      <box flexDirection="row" justifyContent="space-between" gap={2} marginBottom={0} flexShrink={0}>
        <text fg={TUI_COLORS.cyan}>RLM Subagents &amp; Background Tasks</text>
        <text fg={TUI_COLORS.dim}>↑/↓ 选择 · Enter 详情 · Esc 关闭</text>
      </box>

      <text fg={TUI_COLORS.cyan}>Subagents (rlm.gather / rlm.spawn):</text>
      {nodes.length === 0 ? (
        <text fg={TUI_COLORS.dim}>  (no subagents yet)</text>
      ) : (
        <select
          backgroundColor="transparent"
          focusedBackgroundColor="transparent"
          focused={focused}
          options={options}
          selectedIndex={Math.max(0, options.findIndex(option => option.value === highlightedId))}
          onChange={(_idx, option) => setHighlightedId(option?.value ?? null)}
          height={Math.min(6, Math.max(2, nodes.length * 2))}
          selectedBackgroundColor={TUI_COLORS.selBg}
          selectedTextColor={TUI_COLORS.selFg}
          onSelect={(_idx, opt) => {
            if (focused && opt?.value) onSelect(String(opt.value))
          }}
        />
      )}

      <box marginTop={1} flexDirection="column">
        <text fg={TUI_COLORS.purple}>Background tasks (rlm.spawn / sh.bg):</text>
        {bgTasks.length === 0 ? (
          <text fg={TUI_COLORS.dim}>  (none)</text>
        ) : (
          bgTasks.map((t) => {
            const { glyph, fg } = taskStatusStyle(t.status)
            return (
              <text key={t.id} fg={fg}>
                {`${glyph} [${t.kind}] ${t.name} (${t.status} · ${Math.round(t.elapsed_ms / 1000)}s) ${t.cmd}`}
              </text>
            )
          })
        )}
      </box>
    </box>
  )
}
