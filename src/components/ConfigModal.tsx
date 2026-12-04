/** @jsxImportSource @opentui/react */
import { useKeyboard, usePaste } from "@opentui/react"
import { useState } from "react"
import type { DaemonClient } from "../client/daemon-client"
import type { ConfigSnapshot } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface ConfigModalProps {
  config: ConfigSnapshot
  onSave: (draft: Parameters<DaemonClient["setConfig"]>[0]) => void
  onClose: () => void
}

export function ConfigModal({ config, onSave, onClose }: ConfigModalProps) {
  const [field, setField] = useState(config.has_api_key ? 0 : 1)
  const [baseUrl, setBaseUrl] = useState("")
  const [apiKey, setApiKey] = useState("")
  const sameProvider = !baseUrl.trim() || baseUrl.trim().replace(/\/+$/, "") === config.base_url.replace(/\/+$/, "")
  const color = (index: number) => field === index ? TUI_COLORS.accent : TUI_COLORS.dim

  usePaste((event) => {
    if (field !== 1) return
    event.preventDefault()
    const pasted = Buffer.from(event.bytes).toString("utf8").replace(/[\r\n]/g, "")
    setApiKey((key) => key + pasted)
  })

  useKeyboard((key) => {
    if (key.name === "escape") onClose()
    else if (["tab", "up", "down"].includes(key.name)) setField((current) => 1 - current)
    else if (key.name === "return" || key.name === "enter") {
      onSave({
        base_url: baseUrl.trim() || undefined,
        api_key: apiKey.trim() || undefined,
      })
    } else if (field === 1 && key.name === "backspace") {
      setApiKey((current) => current.slice(0, -1))
    } else if (field === 1 && key.sequence.length === 1 && !key.ctrl && !key.meta) {
      setApiKey((current) => current + key.sequence)
    } else return
    key.preventDefault()
  })

  return (
    <box border={["top"]} borderColor={TUI_COLORS.accent}
      paddingLeft={1} paddingRight={1} flexDirection="column" flexShrink={0}>
      <text marginBottom={1} fg={TUI_COLORS.accent}><b>API Config (/config)</b></text>
      <box flexDirection="row" height={1}>
        <text fg={color(0)} width={12}>{field === 0 ? "❯ Base URL:" : "  Base URL:"}</text>
        <input focused={field === 0} flexGrow={1} value={baseUrl} placeholder={config.base_url}
          onInput={setBaseUrl} />
      </box>
      <text fg={color(1)}>{field === 1 ? "❯ API Key:  " : "  API Key:  "}{apiKey ? "••••••••" : sameProvider && config.has_api_key ? config.api_key_masked : "sk-..."}</text>
      <text marginTop={1} fg={TUI_COLORS.dim}>Tab fields · Enter save · Esc cancel</text>
    </box>
  )
}
