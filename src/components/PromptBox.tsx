/** @jsxImportSource @opentui/react */
import {
  defaultTextareaKeyBindings,
  type KeyBinding,
  type TextareaRenderable,
} from "@opentui/core"
import type { RefObject } from "react"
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
  cmd: string
  desc: string
}

export interface PromptBoxProps {
  textareaRef: RefObject<TextareaRenderable | null>
  focused: boolean
  streaming: boolean
  spinnerChar: string
  shellMode?: boolean
  pasteChips: Array<{ id: number; lines: number; bytes: number }>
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
  spinnerChar,
  shellMode = false,
  pasteChips,
  paletteMode,
  paletteOptions,
  paletteIndex,
  onContentChange,
  onSubmitText,
  onSelectPalette,
}: PromptBoxProps) {
  const showPalette = !shellMode && paletteMode !== null && paletteOptions.length > 0
  return (
    <box flexDirection="column" flexShrink={0}>
      {streaming ? (
        <box
          flexDirection="row"
          justifyContent="space-between"
          paddingLeft={1}
          paddingRight={1}
          flexShrink={0}
        >
          <text fg={TUI_COLORS.amber}>{`${spinnerChar} Working...`}</text>
          <text fg={TUI_COLORS.dim}>send your draft when idle · esc to interrupt</text>
        </box>
      ) : null}

      {showPalette ? (
        <box
          backgroundColor={TUI_COLORS.panel}
          paddingLeft={1}
          paddingRight={1}
          flexDirection="column"
          flexShrink={0}
        >
          <box flexDirection="row" justifyContent="space-between" gap={2} flexShrink={0}>
            <text fg={TUI_COLORS.accent}>{paletteMode === "slash" ? "/ 命令" : "@ 文件"}</text>
            <text fg={TUI_COLORS.dim}>↑/↓ 选择 · Tab 补全 · Esc 关闭</text>
          </box>
          <select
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
            {pasteChips.map((p) => `[Pasted #${p.id}: ${p.lines} lines, ${p.bytes}B]`).join("  ")}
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
            maxHeight={6}
            flexGrow={1}
            minWidth={0}
            wrapMode="word"
            keyBindings={PROMPT_KEY_BINDINGS}
            placeholder={
              shellMode
                ? "输入 shell 命令 (Esc / Backspace 退出)..."
                : "输入任务，/ 命令，@ 文件，! Shell..."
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
    </box>
  )
}
