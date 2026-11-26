/** @jsxImportSource @opentui/react */
import type { ConfigSnapshot } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface ConfigModalProps {
  visible: boolean
  config: ConfigSnapshot
  activeField: 0 | 1 | 2
  baseUrlInput: string
  apiKeyInput: string
  modelInput: string
  onChangeBaseUrl: (v: string) => void
  onChangeApiKey: (v: string) => void
  onChangeModel: (v: string) => void
  onSave: () => void
}

export function ConfigModal({
  visible,
  config,
  activeField,
  baseUrlInput,
  apiKeyInput,
  modelInput,
  onChangeBaseUrl,
  onChangeApiKey,
  onChangeModel,
  onSave,
}: ConfigModalProps) {
  if (!visible) return null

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
      <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0}>
        <text fg={TUI_COLORS.accent}>API Config (/config) · ~/.pylon/config.json</text>
        <text fg={TUI_COLORS.dim}>Tab / ↑↓ 切换 · Enter 保存 · Esc 取消</text>
      </box>

      <text fg={TUI_COLORS.dim} flexShrink={0}>
        {`当前状态: ${config.has_api_key ? `已配置 Key (${config.api_key_masked})` : "未配置 API Key"} · 留空字段保持原值`}
      </text>

      <box flexDirection="row" gap={1} marginTop={0} height={1} flexShrink={0}>
        <text fg={activeField === 0 ? TUI_COLORS.accent : TUI_COLORS.dim} width={11} flexShrink={0}>
          {activeField === 0 ? "❯ Base URL:" : "  Base URL:"}
        </text>
        <input
          focused={activeField === 0}
          flexGrow={1}
          minWidth={0}
          value={baseUrlInput}
          placeholder={config.base_url || "https://api.openai.com/v1"}
          onInput={onChangeBaseUrl}
          onSubmit={onSave}
        />
      </box>

      <box flexDirection="row" gap={1} height={1} flexShrink={0}>
        <text fg={activeField === 1 ? TUI_COLORS.accent : TUI_COLORS.dim} width={11} flexShrink={0}>
          {activeField === 1 ? "❯ API Key :" : "  API Key :"}
        </text>
        <input
          focused={activeField === 1}
          flexGrow={1}
          minWidth={0}
          value={apiKeyInput}
          placeholder={config.has_api_key ? `${config.api_key_masked} (输入新 Key 覆盖)` : "sk-..."}
          onInput={onChangeApiKey}
          onSubmit={onSave}
        />
      </box>

      <box flexDirection="row" gap={1} height={1} flexShrink={0}>
        <text fg={activeField === 2 ? TUI_COLORS.accent : TUI_COLORS.dim} width={11} flexShrink={0}>
          {activeField === 2 ? "❯ Model   :" : "  Model   :"}
        </text>
        <input
          focused={activeField === 2}
          flexGrow={1}
          minWidth={0}
          value={modelInput}
          placeholder={config.model || "gpt-5.2-codex"}
          onInput={onChangeModel}
          onSubmit={onSave}
        />
      </box>
    </box>
  )
}
