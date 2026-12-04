/** @jsxImportSource @opentui/react */
import { useKeyboard, usePaste } from "@opentui/react"
import { useState } from "react"
import type { DaemonClient } from "../client/daemon-client"
import type { ConfigSnapshot } from "../client/protocol"
import { TUI_COLORS } from "./theme"

const efforts = ["default", "none", "minimal", "low", "medium", "high", "xhigh"]

export interface ConfigModalProps {
  config: ConfigSnapshot
  models: string[]
  modelStatus: string
  onCredentialsChange: () => void
  onRefresh: (baseUrl?: string, apiKey?: string) => void
  onSave: (draft: Parameters<DaemonClient["setConfig"]>[0]) => void
  onClose: () => void
}

export function ConfigModal({ config, models, modelStatus, onCredentialsChange, onRefresh, onSave, onClose }: ConfigModalProps) {
  const [field, setField] = useState(config.has_api_key ? 2 : 1)
  const [baseUrl, setBaseUrl] = useState("")
  const [apiKey, setApiKey] = useState("")
  const [modelDraft, setModel] = useState<string | undefined>()
  const [effortDraft, setEffort] = useState<string | undefined>()
  const model = modelDraft ?? config.model
  const effort = effortDraft ?? config.reasoning_effort ?? "default"
  const sameProvider = !baseUrl.trim() || baseUrl.trim().replace(/\/+$/, "") === config.base_url.replace(/\/+$/, "")
  const modelIndex = models.indexOf(model)
  const listStart = Math.max(0, Math.min(modelIndex - 1, models.length - 3))
  const color = (index: number) => field === index ? TUI_COLORS.accent : TUI_COLORS.dim

  usePaste((event) => {
    if (field !== 1) return
    event.preventDefault()
    const pasted = Buffer.from(event.bytes).toString("utf8").replace(/[\r\n]/g, "")
    setApiKey((key) => key + pasted)
    onCredentialsChange()
  })

  useKeyboard((key) => {
    const step = key.name === "up" ? -1 : 1
    if (key.name === "escape") onClose()
    else if (key.name === "tab") setField((current) => (current + (key.shift ? 3 : 1)) % 4)
    else if (key.ctrl && key.name === "r") onRefresh(baseUrl.trim() || undefined, apiKey.trim() || undefined)
    else if (key.name === "return" || key.name === "enter") {
      onSave({
        base_url: baseUrl.trim() || undefined,
        api_key: apiKey.trim() || undefined,
        model: model.trim() || undefined,
        reasoning_effort: effort,
      })
    } else if (key.name === "up" || key.name === "down") {
      if (field === 2 && models.length) {
        const next = modelIndex < 0 ? (step > 0 ? 0 : models.length - 1) : (modelIndex + step + models.length) % models.length
        setModel(models[next])
      } else if (field === 3) {
        setEffort(efforts[(efforts.indexOf(effort) + step + efforts.length) % efforts.length])
      } else if (field < 2) setField((current) => (current + step + 4) % 4)
    } else if (field === 1 && key.name === "backspace") {
      setApiKey((current) => current.slice(0, -1))
      onCredentialsChange()
    } else if (field === 1 && key.sequence.length === 1 && !key.ctrl && !key.meta) {
      setApiKey((current) => current + key.sequence)
      onCredentialsChange()
    } else return
    key.preventDefault()
  })

  return (
    <box border={["top"]} borderColor={TUI_COLORS.dimBorder} backgroundColor={TUI_COLORS.dock}
      paddingLeft={1} paddingRight={1} flexDirection="column" flexShrink={0}>
      <text fg={TUI_COLORS.accent}>API Config (/config) · ~/.pylon/config.json</text>
      <text fg={TUI_COLORS.dim}>Tab fields · ↑↓ browse · Ctrl+R refresh · Enter save · Esc cancel</text>
      <box flexDirection="row" height={1}>
        <text fg={color(0)} width={12}>{field === 0 ? "❯ Base URL:" : "  Base URL:"}</text>
        <input focused={field === 0} flexGrow={1} value={baseUrl} placeholder={config.base_url}
          onInput={(value) => {
            setBaseUrl(value)
            onCredentialsChange()
          }} />
      </box>
      <text fg={color(1)}>{field === 1 ? "❯ API Key : " : "  API Key : "}{apiKey ? "••••••••" : sameProvider && config.has_api_key ? config.api_key_masked : "sk-..."}</text>
      <box flexDirection="row" height={1}>
        <text fg={color(2)} width={12}>{field === 2 ? "❯ Model   :" : "  Model   :"}</text>
        <input focused={field === 2} flexGrow={1} value={model} placeholder="Enter model ID" onInput={setModel} />
      </box>
      {modelStatus && <text fg={TUI_COLORS.dim}>{modelStatus}</text>}
      {models.slice(listStart, listStart + 3).map((id) => (
        <text key={id} fg={id === model ? TUI_COLORS.accent : TUI_COLORS.dim}>{id === model ? "    › " : "      "}{id}</text>
      ))}
      <text fg={color(3)}>{field === 3 ? "❯ Effort  : " : "  Effort  : "}{effort}</text>
    </box>
  )
}
