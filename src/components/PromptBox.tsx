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
  pasteChips,
  paletteMode,
  paletteOptions,
  paletteIndex,
  onContentChange,
  onSubmitText,
  onSelectPalette,
}: PromptBoxProps) {
  return (
    <box flexDirection="column" marginLeft={1} marginRight={1} flexShrink={0}>
      {streaming ? (
        <box
          border
          borderStyle="rounded"
          borderColor={TUI_COLORS.cyan}
          paddingLeft={1}
          paddingRight={1}
          marginBottom={0}
          flexShrink={0}
        >
          <text fg={TUI_COLORS.cyan}>
            {`${spinnerChar} Running PTC / Agent turn...   [Esc] Interrupt`}
          </text>
        </box>
      ) : null}

      {paletteMode && paletteOptions.length > 0 ? (
        <box
          border
          borderStyle="rounded"
          borderColor={TUI_COLORS.accent}
          title={paletteMode === "slash" ? "Commands <select>" : "Workspace Files (@path)"}
          bottomTitle="↑/↓ · Enter"
          bottomTitleAlignment="right"
          paddingLeft={1}
          paddingRight={1}
          flexShrink={0}
        >
          <select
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
        border
        borderStyle="rounded"
        borderColor={focused ? TUI_COLORS.accent : TUI_COLORS.border}
        title="Prompt"
        bottomTitle="Enter 发送 · Shift+Enter / Ctrl+J 换行"
        bottomTitleAlignment="right"
        paddingLeft={1}
        paddingRight={1}
        flexDirection="column"
        flexShrink={0}
      >
        {pasteChips.length > 0 ? (
          <text fg={TUI_COLORS.cyan}>
            {pasteChips.map((p) => `[Pasted #${p.id}: ${p.lines} lines, ${p.bytes}B]`).join("  ")}
          </text>
        ) : null}

        <box flexDirection="row" gap={1}>
          <text fg={TUI_COLORS.accent} flexShrink={0}>{">"}</text>
          <textarea
            ref={textareaRef}
            focused={focused}
            minHeight={1}
            maxHeight={6}
            flexGrow={1}
            minWidth={0}
            wrapMode="word"
            keyBindings={PROMPT_KEY_BINDINGS}
            placeholder="输入任务、!python_code 直接执行、@ 引用文件、或 / 命令菜单..."
            onContentChange={() => {
              onContentChange(textareaRef.current?.plainText ?? "")
            }}
            onSubmit={() => {
              const selectedOpt = paletteMode ? paletteOptions[paletteIndex] : undefined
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
