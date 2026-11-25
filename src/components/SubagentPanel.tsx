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

export function SubagentPanel({
  nodes,
  bgTasks,
  selectedId,
  onSelect,
  onKillBg,
  onClose,
}: SubagentPanelProps) {
  const selected = selectedId ? nodes.find((n) => n.id === selectedId) : undefined

  if (selected) {
    return (
      <box
        border
        borderStyle="rounded"
        borderColor={TUI_COLORS.cyan}
        title={`Subagent: ${selected.name} · [Esc back]`}
        paddingLeft={1}
        paddingRight={1}
        margin={1}
        flexDirection="column"
        flexGrow={1}
      >
        <text fg={TUI_COLORS.dim}>{`${selected.task} (${selected.duration} · ${selected.tokens})`}</text>
        <scrollbox flexGrow={1} marginTop={1}>
          {selected.logs.map((line, i) => (
            <text key={`${selected.id}-${i}`}>
              {line}
            </text>
          ))}
        </scrollbox>
      </box>
    )
  }

  return (
    <box
      border
      borderStyle="rounded"
      borderColor={TUI_COLORS.cyan}
      title="RLM Subagents & Background Tasks"
      bottomTitle="[Esc close]"
      bottomTitleAlignment="right"
      paddingLeft={1}
      paddingRight={1}
      marginLeft={1}
      marginRight={1}
      marginBottom={1}
      flexDirection="column"
    >
      <text fg={TUI_COLORS.cyan}>Foreground rlm.gather tree:</text>
      {nodes.length === 0 ? (
        <text fg={TUI_COLORS.dim}>  (no foreground rlm.gather runs yet)</text>
      ) : (
        <select
          options={nodes.map((n) => ({
            name: `${n.status === "done" ? "✓" : "⠋"} ${n.name} (${n.duration})`,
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
  )
}
