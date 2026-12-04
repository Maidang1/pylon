/** @jsxImportSource @opentui/react */
import type { BackgroundTaskInfo, RlmNode } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface SubagentPanelProps {
  nodes: RlmNode[]
  bgTasks: BackgroundTaskInfo[]
  selectedId: string | null
  onSelect: (id: string | null) => void
  onKillBg: (id: string) => void
  onClose: () => void
}

const STATUS_ICON: Record<string, string> = {
  queued: "…",
  running: "⠋",
  done: "✓",
  failed: "✗",
  killed: "■",
}

export function SubagentPanel({
  nodes,
  bgTasks,
  selectedId,
  onSelect,
}: SubagentPanelProps) {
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
          <text fg={TUI_COLORS.dim}>Esc 返回</text>
        </box>
        <text fg={TUI_COLORS.dim}>{`${selected.task} (${selected.duration} · ${selected.tokens})`}</text>
        <scrollbox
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
        <text fg={TUI_COLORS.dim}>Esc 关闭</text>
      </box>

      <text fg={TUI_COLORS.cyan}>Subagents (rlm.gather / rlm.spawn):</text>
      {nodes.length === 0 ? (
        <text fg={TUI_COLORS.dim}>  (no subagents yet)</text>
      ) : (
        <select
          backgroundColor="transparent"
          focusedBackgroundColor="transparent"
          options={nodes.map((n) => ({
            name: `${STATUS_ICON[n.status] ?? "?"} ${n.name} (${n.status} · ${n.duration} · ${n.tokens})`,
            description: n.task,
            value: n.id,
          }))}
          height={Math.min(6, Math.max(2, nodes.length * 2))}
          selectedBackgroundColor={TUI_COLORS.selBg}
          selectedTextColor={TUI_COLORS.selFg}
          onSelect={(_idx, opt) => {
            if (opt?.value) onSelect(String(opt.value))
          }}
        />
      )}

      <box marginTop={1} flexDirection="column">
        <text fg={TUI_COLORS.purple}>Background tasks (rlm.spawn / sh.bg):</text>
        {bgTasks.length === 0 ? (
          <text fg={TUI_COLORS.dim}>  (none)</text>
        ) : (
          bgTasks.map((t) => (
            <text key={t.id} fg={t.status === "running" ? TUI_COLORS.amber : TUI_COLORS.green}>
              {`${t.status === "running" ? "●" : "✓"} [${t.kind}] ${t.name} (${t.status} · ${Math.round(t.elapsed_ms / 1000)}s) ${t.cmd}`}
            </text>
          ))
        )}
      </box>
    </box>
  )
}
