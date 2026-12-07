/** @jsxImportSource @opentui/react */
import { useKeyboard, useTerminalDimensions } from "@opentui/react"
import { useState } from "react"
import type { ConfigModalProps } from "./ConfigModal"
import { TUI_COLORS as colors } from "./theme"

const fallbackLevels = {
  responses: ["none", "minimal", "low", "medium", "high", "xhigh"],
  anthropic: ["none", "low", "medium", "high", "xhigh", "max"],
}

interface Props extends ConfigModalProps {
  reasoningLevels: Record<string, string[]>
  models: string[]
  modelStatus: string
  onRefresh: () => void
}

export function ModelPicker({ config, models, reasoningLevels, modelStatus, onRefresh, onSave, onClose }: Props) {
  const { height, width } = useTerminalDimensions()
  const [selection, setSelection] = useState<string | null | undefined>()
  const [custom, setCustom] = useState("")
  const [effortDraft, setEffort] = useState<string>()
  const ids = config.model && !models.includes(config.model) ? [config.model, ...models] : models
  const options = [...ids, null]
  const selected = selection === null ? null : selection && ids.includes(selection) ? selection : config.model || options[0]
  const model = selected ?? custom.trim()
  const savedEffort = config.reasoning_effort ?? "default"
  const reported = Object.hasOwn(reasoningLevels, model) ? reasoningLevels[model] : undefined
  const provider = config.provider ?? "responses"
  const levels = reported ?? fallbackLevels[provider]
  const savedCustomEffort = !reported && provider === "responses" && model === config.model ? [savedEffort] : []
  const efforts = [...new Set(["default", ...levels.filter(Boolean), ...savedCustomEffort])]
  const preferred = effortDraft ?? savedEffort
  const effort = efforts.includes(preferred) ? preferred : "default"
  const index = options.indexOf(selected ?? null)
  const count = Math.max(1, Math.min(10, height - 12))
  const start = Math.max(0, Math.min(index - Math.floor(count / 2), options.length - count))
  const remaining = Math.max(0, options.length - start - count)

  useKeyboard((key) => {
    if (key.name === "escape") onClose()
    else if (key.ctrl && key.name === "r") onRefresh()
    else if (key.name === "up" || key.name === "down") {
      const step = key.name === "up" ? -1 : 1
      setSelection(options[(index + step + options.length) % options.length])
    } else if (key.name === "left" || key.name === "right") {
      if (selected === null && !key.ctrl) return
      const step = key.name === "left" ? -1 : 1
      setEffort(efforts[(efforts.indexOf(effort) + step + efforts.length) % efforts.length])
    } else if (key.name === "return" || key.name === "enter") {
      if (model) onSave({ model, reasoning_effort: effort })
    } else return
    key.preventDefault()
  })

  return (
    <box border={["top"]} borderColor={colors.accent} flexDirection="column" flexShrink={0} paddingX={1}>
      <text fg={colors.accent}><b>Select model</b> · {provider}</text>
      <text fg={colors.muted}>Choose the default model for new sessions.</text>
      <box marginTop={1} flexDirection="column">
        {options.slice(start, start + count).map((id, offset) => {
          const active = id === selected
          const number = String(start + offset + 1).padStart(String(options.length).length)
          return <text key={id === null ? "custom" : `model:${id}`} height={1} truncate fg={active ? colors.accent : colors.fg}>
            {active ? "❯ " : "  "}{number}. {id ?? "Enter a model ID…"}{id && id === config.model ? " ✓" : ""}
          </text>
        })}
        {remaining > 0 && <text fg={colors.dim}>  ↓ {remaining} more</text>}
        {selected === null && <input focused value={custom} placeholder="Model ID" onInput={setCustom} />}
        {modelStatus && <text fg={colors.dim}>{modelStatus}</text>}
      </box>
      {efforts.length > 1 && <text marginTop={1} fg={colors.fg}>Effort: {effort}  <span fg={colors.dim}>{selected === null ? "Ctrl+←/→" : "←/→"} to adjust</span></text>}
      <text fg={colors.dim}>{width >= 64 ? "↑/↓ to browse · Ctrl+R to refresh · Enter to save · Esc to cancel" : "↑↓ browse · ^R refresh · Enter save · Esc cancel"}</text>
    </box>
  )
}
