/** @jsxImportSource @opentui/react */
import {
  defaultTextareaKeyBindings,
  type KeyBinding,
  type TextareaRenderable,
} from "@opentui/core"
import { useTerminalDimensions } from "@opentui/react"
import type { RefObject } from "react"
import { useSpinnerChar } from "./spinner"
import { TUI_COLORS } from "./theme"

const PROMPT_KEY_BINDINGS: KeyBinding[] = [
  ...defaultTextareaKeyBindings.filter(
    (b) => b.name !== "return" && b.name !== "kpenter",
  ),
  { name: "return", shift: true, action: "newline" },
  { name: "kpenter", shift: true, action: "newline" },
  { name: "return", meta: true, action: "newline" },
  { name: "kpenter", meta: true, action: "newline" },
  { name: "linefeed", action: "newline" },
  { name: "j", ctrl: true, action: "newline" },
  { name: "return", action: "submit" },
  { name: "kpenter", action: "submit" },
]

export interface PaletteOption {
  takesArgs?: boolean
  cmd: string
  desc: string
}

function SlashPalette({ options, index, onSelect }: {
  options: PaletteOption[]
  index: number
  onSelect: (cmd: string) => void
}) {
  const { width, height } = useTerminalDimensions()
  const visibleRows = Math.max(1, Math.min(8, height - 10))
  const start = Math.max(0, index - visibleRows + 1)
  const remaining = Math.max(0, options.length - start - visibleRows)
  const commandWidth = Math.max(8, Math.min(38, Math.floor(width / 4)))

  return (
    <box flexDirection="column" paddingX={1} flexShrink={0}>
      {options.slice(start, start + visibleRows).map((option, offset) => {
        const selected = start + offset === index
        const color = selected ? TUI_COLORS.accent : TUI_COLORS.muted
        return (
          <box key={`${option.cmd}-${start + offset}`} flexDirection="row" height={1}
            onMouseDown={(event) => { if (event.button === 0) onSelect(option.cmd) }}>
            <text width={2} fg={color}>{selected ? "❯" : " "}</text>
            <text width={commandWidth} height={1} wrapMode="none" truncate fg={color}>{option.cmd}</text>
            <text flexGrow={1} minWidth={0} marginLeft={1} height={1} wrapMode="none" truncate fg={color}>{option.desc.replace(/\s+/g, " ")}</text>
          </box>
        )
      })}
      {(start > 0 || remaining > 0) && (
        <text fg={TUI_COLORS.dim} marginLeft={2} height={1} wrapMode="none" truncate>
          {[start > 0 && `↑ ${start} more`, remaining > 0 && `↓ ${remaining} more`].filter(Boolean).join("  ")}
        </text>
      )}
    </box>
  )
}

// Owns the spinner so its ticks re-render only this line.
function WorkingLine({ width }: { width: number }) {
  const spinnerChar = useSpinnerChar(true)
  return (
    <box
      flexDirection="row"
      justifyContent="space-between"
      paddingLeft={1}
      paddingRight={1}
      flexShrink={0}
    >
      <text fg={TUI_COLORS.amber}>{`${spinnerChar} Working...`}</text>
      <text fg={TUI_COLORS.dim}>{width >= 60 ? "send your draft when idle · esc to interrupt" : "Esc 中断"}</text>
    </box>
  )
}

export interface PromptBoxProps {
  textareaRef: RefObject<TextareaRenderable | null>
  focused: boolean
  streaming: boolean
  shellMode?: boolean
  pasteChips: Array<{ id: number; lines?: number; bytes: number }>
  paletteMode: "slash" | "file" | null
  paletteOptions: PaletteOption[]
  paletteIndex: number
  onContentChange: (text: string) => void
  onSubmitText: (text: string) => void
  onSelectPalette: (cmd: string) => void
}

export function PromptBox({
  textareaRef,
  focused,
  streaming,
  shellMode = false,
  pasteChips,
  paletteMode,
  paletteOptions,
  paletteIndex,
  onContentChange,
  onSubmitText,
  onSelectPalette,
}: PromptBoxProps) {
  const { width, height } = useTerminalDimensions()
  const showPalette = !shellMode && paletteMode !== null && paletteOptions.length > 0
  return (
    <box flexDirection="column" flexShrink={0}>
      {streaming ? <WorkingLine width={width} /> : null}

      {showPalette && paletteMode === "file" ? (
        <box
          paddingLeft={1}
          paddingRight={1}
          flexDirection="column"
          flexShrink={0}
        >
          <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0}>
            <text fg={TUI_COLORS.accent}>@ 文件</text>
            <text fg={TUI_COLORS.dim}>↑/↓ 选择 · Tab 补全 · Esc 关闭</text>
          </box>
          <select
            backgroundColor="transparent"
            focusedBackgroundColor="transparent"
            ref={(el) => {
              if (el) el.focusable = false
            }}
            selectedIndex={paletteIndex}
            options={paletteOptions.map((o) => ({
              name: o.cmd,
              description: o.desc,
              value: o.cmd,
            }))}
            height={Math.min(6, paletteOptions.length * 2)}
            selectedBackgroundColor={TUI_COLORS.selBg}
            selectedTextColor={TUI_COLORS.selFg}
            onSelect={(_idx, opt) => {
              if (opt?.value) onSelectPalette(String(opt.value))
            }}
          />
        </box>
      ) : null}

      <box
        border={["top", "bottom"]}
        borderColor={shellMode ? TUI_COLORS.pink : TUI_COLORS.dimBorder}
        paddingLeft={1}
        paddingRight={1}
        flexDirection="column"
        flexShrink={0}
        onMouseDown={(event) => {
          if (!focused || event.button !== 0) return
          const ta = textareaRef.current
          if (ta && !ta.isDestroyed && !ta.focused) ta.focus()
        }}
      >
        {pasteChips.length > 0 ? (
          <text fg={TUI_COLORS.cyan}>
            {pasteChips.map((p) => p.lines === undefined ? `[Image #${p.id}: ${p.bytes}B]` : `[Pasted #${p.id}: ${p.lines} lines, ${p.bytes}B]`).join("  ")}
          </text>
        ) : null}

        <box flexDirection="row" gap={1}>
          <text
            fg={shellMode ? (focused ? TUI_COLORS.pink : TUI_COLORS.dim) : focused ? TUI_COLORS.fgBright : TUI_COLORS.dim}
            flexShrink={0}
          >
            {shellMode ? "!" : "❯"}
          </text>
          <textarea
            ref={textareaRef}
            focused={focused}
            minHeight={1}
            maxHeight={Math.max(1, Math.min(6, Math.floor(height / 3)))}
            flexGrow={1}
            minWidth={0}
            wrapMode="word"
            keyBindings={PROMPT_KEY_BINDINGS}
            placeholder={
              shellMode
                ? "输入 Shell 命令…"
                : "输入任务，或 / 选择命令…"
            }
            onContentChange={() => {
              onContentChange(textareaRef.current?.plainText ?? "")
            }}
            onSubmit={() => {
              const selectedOpt = !shellMode && paletteMode ? paletteOptions[paletteIndex] : undefined
              if (selectedOpt) {
                onSelectPalette(selectedOpt.cmd)
                return
              }
              const val = textareaRef.current?.plainText ?? ""
              onSubmitText(val)
            }}
          />
        </box>
      </box>
      {showPalette && paletteMode === "slash" && (
        <SlashPalette options={paletteOptions} index={paletteIndex} onSelect={onSelectPalette} />
      )}
    </box>
  )
}
