/** @jsxImportSource @opentui/react */
import type { McpServerStatus, McpState } from "../client/protocol"
import { onLeftClick } from "./mouse"
import { TUI_COLORS } from "./theme"

export interface McpPanelProps {
  visible: boolean
  mcpState: McpState | null
  selectedIndex?: number
  expandedTools?: boolean
  onToolsChange?: (index: number, expanded: boolean) => void
}

const STATUS_COLORS: Record<McpServerStatus, string> = {
  ready: TUI_COLORS.green,
  connecting: TUI_COLORS.amber,
  failed: TUI_COLORS.red,
  disabled: TUI_COLORS.dim,
  untrusted: TUI_COLORS.amber,
}

export function McpPanel({
  visible,
  mcpState,
  selectedIndex = 0,
  expandedTools = false,
  onToolsChange,
}: McpPanelProps) {
  if (!visible) return null

  const servers = mcpState?.servers ?? []
  const clampedIdx = servers.length > 0 ? Math.min(Math.max(0, selectedIndex), servers.length - 1) : 0
  const selectedServer = servers[clampedIdx]

  function toggleRow(index: number) {
    onToolsChange?.(index, index !== clampedIdx || !expandedTools)
  }
  const onHeaderMouseUp = onLeftClick(selectedServer ? () => toggleRow(clampedIdx) : undefined)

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
      <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0} onMouseUp={onHeaderMouseUp}>
        <text fg={TUI_COLORS.cyan}>
          {`MCP Servers (/mcp · ${mcpState?.ready ?? 0}/${mcpState?.enabled ?? 0} ready${(mcpState?.failed ?? 0) > 0 ? ` · ${mcpState?.failed} failed` : ""})`}
        </text>
        <text fg={TUI_COLORS.dim}>
          ↑/↓ 选择 · t/Enter 展开工具 · e 启用/禁用 · r 重连 · a/x 信任/拒绝 · Esc 关闭
        </text>
      </box>

      {(mcpState?.diagnostics ?? []).map((diag, i) => (
        <text key={`mcp-diag-${i}`} fg={TUI_COLORS.amber} wrapMode="word">
          {`⚠ ${diag}`}
        </text>
      ))}

      {servers.length === 0 ? (
        <text fg={TUI_COLORS.dim}>No MCP servers configured (.mcp.json or ~/.pylon/config.json).</text>
      ) : (
        <scrollbox focusable={false} height={Math.min(10, Math.max(2, servers.length * 2))}>
          <box flexDirection="column">
            {servers.map((srv, idx) => {
              const isSel = idx === clampedIdx
              const statusColor = STATUS_COLORS[srv.status] ?? TUI_COLORS.fg
              const targetDisp = srv.transport === "http" ? srv.url || "" : srv.command || ""
              return (
                <box
                  key={`${srv.source}-${srv.name}`}
                  onMouseUp={onLeftClick(() => toggleRow(idx))}
                  backgroundColor={isSel ? TUI_COLORS.hl : undefined}
                  paddingLeft={0}
                  paddingRight={1}
                  flexDirection="column"
                  flexShrink={0}
                >
                  <box flexDirection="row" gap={1} flexShrink={0}>
                    <text fg={isSel ? TUI_COLORS.accent : TUI_COLORS.dim} flexShrink={0}>
                      {isSel ? "❯" : " "}
                    </text>
                    <text fg={TUI_COLORS.fgBright} flexShrink={0}>
                      {`${isSel && expandedTools ? "▾" : "▸"} ${srv.name}`}
                    </text>
                    <text fg={statusColor} flexShrink={0}>
                      {`[${srv.status}${srv.trust_pending ? " · needs approval" : ""}]`}
                    </text>
                    <text fg={TUI_COLORS.dim} flexShrink={0}>
                      {`[${srv.source} · ${srv.transport}] · ${srv.tools_count} tools`}
                    </text>
                  </box>
                  {targetDisp ? (
                    <box paddingLeft={2} flexShrink={0}>
                      <text fg={TUI_COLORS.dim} wrapMode="none">{targetDisp}</text>
                    </box>
                  ) : null}
                  {srv.error ? (
                    <box paddingLeft={2} flexShrink={0}>
                      <text fg={TUI_COLORS.red} wrapMode="word">{`Error: ${srv.error}`}</text>
                    </box>
                  ) : null}
                  {srv.stderr ? (
                    <box paddingLeft={2} flexShrink={0}>
                      <text fg={TUI_COLORS.muted} wrapMode="word">
                        {`stderr: ${srv.stderr.split("\n").slice(-3).join(" | ")}`}
                      </text>
                    </box>
                  ) : null}
                </box>
              )
            })}
          </box>
        </scrollbox>
      )}

      {expandedTools && selectedServer ? (
        <box
          paddingLeft={1}
          paddingRight={1}
          marginTop={0}
          flexDirection="column"
          flexShrink={0}
        >
          <text fg={TUI_COLORS.cyan} onMouseUp={onHeaderMouseUp}>
            {`Tools on ${selectedServer.name} (${selectedServer.tools.length}):`}
          </text>
          {selectedServer.tools.length === 0 ? (
            <text fg={TUI_COLORS.dim}>No tools advertised.</text>
          ) : (
            <scrollbox focusable={false} height={Math.min(8, selectedServer.tools.length * 2)}>
              <box flexDirection="column">
                {selectedServer.tools.map((t) => (
                  <box key={t.name} flexDirection="row" gap={1} flexShrink={0}>
                    <text fg={t.read_only ? TUI_COLORS.green : TUI_COLORS.amber} flexShrink={0}>
                      {t.read_only ? "[ro]" : "[rw]"}
                    </text>
                    <text fg={t.disabled ? TUI_COLORS.dim : TUI_COLORS.fgBright} flexShrink={0}>
                      {`${t.name}${t.disabled ? " (disabled)" : ""}`}
                    </text>
                    {t.description ? (
                      <text fg={TUI_COLORS.muted} wrapMode="none">
                        {`- ${t.description}`}
                      </text>
                    ) : null}
                  </box>
                ))}
              </box>
            </scrollbox>
          )}
        </box>
      ) : null}
    </box>
  )
}
