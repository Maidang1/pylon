/** @jsxImportSource @opentui/react */
import type { TextareaRenderable } from "@opentui/core"
import { usePaste, useRenderer } from "@opentui/react"
import { testRender } from "@opentui/react/test-utils"
import { describe, expect, test } from "bun:test"
import { act, useMemo, useState } from "react"
import type { TimelineEntry } from "../src/client/protocol"
import { ConfigModal } from "../src/components/ConfigModal"
import { HelpOverlay } from "../src/components/HelpOverlay"
import { PromptBox } from "../src/components/PromptBox"
import { StatusBar } from "../src/components/StatusBar"
import { createTuiSyntaxStyle } from "../src/components/theme"
import { Timeline } from "../src/components/Timeline"
import { SLASH_COMMANDS } from "../src/index"

describe("TUI layout, ConfigModal, and multiline PromptBox", () => {
  test("1. ConfigModal preserves API Key field and PromptBox borders stay intact with long timeline", async () => {
    const textareaRef: { current: TextareaRenderable | null } = { current: null }
    const entries: TimelineEntry[] = Array.from({ length: 12 }, (_, i) => ({
      id: `u-${i}`,
      kind: "user",
      text: `Message ${i}\nline 2\nline 3\nline 4`,
    }))

    function Harness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <box flexDirection="column" height="100%">
          <box flexDirection="row" justifyContent="space-between" paddingLeft={1} paddingRight={1} height={1} flexShrink={0}>
            <text>header</text>
          </box>
          <box flexDirection="row" flexGrow={1} flexBasis={0} minHeight={0}>
            <box flexDirection="column" flexGrow={1} flexBasis={0} minHeight={0} minWidth={0}>
              <Timeline
                entries={entries}
                collapsedPtc={false}
                thinkingExpanded={false}
                syntaxStyle={syntaxStyle}
              />
            </box>
          </box>
          <ConfigModal
            visible
            config={{
              base_url: "https://api.openai.com/v1",
              model: "gpt-5.2-codex",
              has_api_key: false,
              api_key_masked: "",
            }}
            activeField={1}
            baseUrlInput="https://api.openai.com/v1"
            apiKeyInput=""
            modelInput="gpt-5.2-codex"
            onChangeBaseUrl={() => {}}
            onChangeApiKey={() => {}}
            onChangeModel={() => {}}
            onSave={() => {}}
          />
          <PromptBox
            textareaRef={textareaRef}
            focused={false}
            streaming={false}
            spinnerChar="⠋"
            pasteChips={[]}
            paletteMode={null}
            paletteOptions={[]}
            paletteIndex={0}
            onContentChange={() => {}}
            onSubmitText={() => {}}
            onSelectPalette={() => {}}
          />
          <StatusBar
            sessionId="sess-default"
            varsCount={0}
            bgRunningCount={0}
            skillsCount={0}
            mode="ask"
            ctxPercent={32}
          />
        </box>
      )
    }

    const setup = await testRender(<Harness />, { width: 100, height: 24 })
    try {
      await setup.renderOnce()
      act(() => {
        textareaRef.current?.setText("q".repeat(180))
      })
      await setup.renderOnce()
      const frame = setup.captureCharFrame()
      const lines = frame.split("\n")

      expect(frame).toContain("Base URL:")
      expect(frame).toContain("API Key :")
      expect(frame).toContain("Model   :")
      expect(frame).toContain("sk-...")
      expect(frame).toContain("Prompt")

      const promptBottomLine = lines.find((l) => l.includes("Enter 发送"))
      expect(promptBottomLine).toBeDefined()
      expect(promptBottomLine).toContain("╰")
      expect(promptBottomLine).toContain("╯")
      expect(promptBottomLine).not.toContain("qqq")

      const statusLine = lines.find((l) => l.includes("sess-default"))
      expect(statusLine).toBeDefined()
      expect(statusLine).not.toContain("qqq")
    } finally {
      setup.renderer.destroy()
    }
  })

  test("2. PromptBox wraps long ASCII/CJK, grows up to maxHeight=6, scrolls, and shrinks back on clear", async () => {
    const textareaRef: { current: TextareaRenderable | null } = { current: null }

    function Harness() {
      return (
        <box flexDirection="column" height="100%">
          <box flexGrow={1} flexBasis={0} minHeight={0} />
          <PromptBox
            textareaRef={textareaRef}
            focused
            streaming={false}
            spinnerChar="⠋"
            pasteChips={[]}
            paletteMode={null}
            paletteOptions={[]}
            paletteIndex={0}
            onContentChange={() => {}}
            onSubmitText={() => {}}
            onSelectPalette={() => {}}
          />
          <StatusBar
            sessionId="sess-default"
            varsCount={0}
            bgRunningCount={0}
            skillsCount={0}
            mode="ask"
            ctxPercent={10}
          />
        </box>
      )
    }

    const setup = await testRender(<Harness />, { width: 100, height: 20 })
    try {
      await setup.renderOnce()
      expect(textareaRef.current?.height).toBe(1)

      // Long ASCII wrapping
      act(() => {
        textareaRef.current?.setText("q".repeat(240))
      })
      await setup.renderOnce()
      const taHeightAscii = textareaRef.current?.height ?? 0
      expect(taHeightAscii).toBeGreaterThan(1)
      expect(taHeightAscii).toBeLessThanOrEqual(6)

      const asciiFrame = setup.captureCharFrame()
      const asciiLines = asciiFrame.split("\n")
      expect(asciiFrame).toContain("│ > q")
      const bottomLine = asciiLines.find((l) => l.includes("Enter 发送"))
      expect(bottomLine).toContain("╰")
      expect(bottomLine).toContain("╯")
      const statusLine = asciiLines.find((l) => l.includes("sess-default"))
      expect(statusLine).toContain("Mode: Ask")
      expect(statusLine).not.toContain("qqq")

      // Long CJK wrapping
      act(() => {
        textareaRef.current?.setText(
          "这是一段很长的中文测试文本用来验证多行自动换行是否正常显示不会被截断并且边框完整这是一段很长的中文测试文本用来验证多行自动换行是否正常显示不会被截断并且边框完整",
        )
      })
      await setup.renderOnce()
      expect(textareaRef.current?.height).toBeGreaterThan(1)
      const cjkFrame = setup.captureCharFrame()
      expect(cjkFrame).toContain("这是一段")
      expect(cjkFrame).toContain("边框完整")

      // 8 explicit lines caps at maxHeight=6 and scrolls
      act(() => {
        textareaRef.current?.clear()
        for (let i = 1; i <= 8; i++) {
          textareaRef.current?.insertText(`line ${i}`)
          if (i < 8) textareaRef.current?.newLine()
        }
      })
      await setup.renderOnce()
      expect(textareaRef.current?.height).toBe(6)
      expect(textareaRef.current?.scrollY).toBeGreaterThan(0)
      const scrollFrame = setup.captureCharFrame()
      expect(scrollFrame).toContain("line 8")

      // Clearing shrinks back to 1
      act(() => {
        textareaRef.current?.clear()
      })
      await setup.renderOnce()
      expect(textareaRef.current?.height).toBe(1)
    } finally {
      setup.renderer.destroy()
    }
  })

  test("3. Paste routing: ConfigModal API Key receives paste without leaking, PromptBox avoids duplication and collapses >4 lines", async () => {
    const textareaRef: { current: TextareaRenderable | null } = { current: null }
    let setShowConfigFn: (v: boolean) => void = () => {}
    let latestApiKey = ""
    let latestChips: Array<{ id: number; lines: number; bytes: number; text: string }> = []

    function PasteHarness() {
      const [showConfig, setShowConfig] = useState(true)
      const [apiKey, setApiKey] = useState("")
      const [pasteChips, setPasteChips] = useState<Array<{ id: number; lines: number; bytes: number; text: string }>>([])
      setShowConfigFn = setShowConfig
      latestApiKey = apiKey
      latestChips = pasteChips

      const promptFocused = !showConfig

      usePaste((event) => {
        if (!promptFocused) return
        const pastedText = Buffer.from(event.bytes).toString("utf8")
        const lineCount = pastedText.split("\n").length
        if (lineCount > 4) {
          event.preventDefault()
          setPasteChips((prev) => [
            ...prev,
            {
              id: prev.length + 1,
              lines: lineCount,
              bytes: event.bytes.byteLength,
              text: pastedText,
            },
          ])
        }
      })

      return (
        <box flexDirection="column" height="100%">
          <box flexGrow={1} flexBasis={0} minHeight={0} />
          <ConfigModal
            visible={showConfig}
            config={{
              base_url: "https://api.openai.com/v1",
              model: "gpt-5.2-codex",
              has_api_key: false,
              api_key_masked: "",
            }}
            activeField={1}
            baseUrlInput="https://api.openai.com/v1"
            apiKeyInput={apiKey}
            modelInput="gpt-5.2-codex"
            onChangeBaseUrl={() => {}}
            onChangeApiKey={setApiKey}
            onChangeModel={() => {}}
            onSave={() => {}}
          />
          <PromptBox
            textareaRef={textareaRef}
            focused={promptFocused}
            streaming={false}
            spinnerChar="⠋"
            pasteChips={pasteChips}
            paletteMode={null}
            paletteOptions={[]}
            paletteIndex={0}
            onContentChange={() => {}}
            onSubmitText={() => {}}
            onSelectPalette={() => {}}
          />
        </box>
      )
    }

    const setup = await testRender(<PasteHarness />, { width: 80, height: 24 })
    try {
      await setup.renderOnce()

      // A) ConfigModal API Key receives paste without leaking into PromptBox
      await act(async () => {
        await setup.mockInput.pasteBracketedText("sk-test-secret")
      })
      await setup.renderOnce()
      expect(latestApiKey).toBe("sk-test-secret")
      expect(textareaRef.current?.plainText).toBe("")

      // B) Switch focus to PromptBox; <=4 line paste inserts exactly once
      act(() => {
        setShowConfigFn(false)
      })
      await setup.renderOnce()
      await act(async () => {
        await setup.mockInput.pasteBracketedText("line1\nline2")
      })
      await setup.renderOnce()
      expect(textareaRef.current?.plainText).toBe("line1\nline2")

      // C) >4 line paste collapses into chip and does NOT insert into textarea
      act(() => {
        textareaRef.current?.clear()
      })
      await setup.renderOnce()
      await act(async () => {
        await setup.mockInput.pasteBracketedText("l1\nl2\nl3\nl4\nl5\nl6")
      })
      await setup.renderOnce()
      expect(textareaRef.current?.plainText).toBe("")
      expect(latestChips.length).toBe(1)
      expect(latestChips[0]?.lines).toBe(6)
    } finally {
      setup.renderer.destroy()
    }
  })

  test("4. /clear command is listed in slash palette & HelpOverlay and resets Timeline to Ready state", async () => {
    expect(SLASH_COMMANDS.some((c) => c.cmd === "/clear")).toBe(true)

    const textareaRef: { current: TextareaRenderable | null } = { current: null }
    let clearFn: () => void = () => {}

    function ClearHarness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      const [entries, setEntries] = useState<TimelineEntry[]>([
        { id: "u-1", kind: "user", text: "Hello before clear" },
        { id: "a-1", kind: "assistant", text: "Reply before clear" },
      ])
      clearFn = () => setEntries([])

      return (
        <box flexDirection="column" height="100%">
          <box flexDirection="row" flexGrow={1} flexBasis={0} minHeight={0}>
            <Timeline
              entries={entries}
              collapsedPtc={false}
              thinkingExpanded={false}
              syntaxStyle={syntaxStyle}
            />
          </box>
          <HelpOverlay visible />
          <PromptBox
            textareaRef={textareaRef}
            focused
            streaming={false}
            spinnerChar="⠋"
            pasteChips={[]}
            paletteMode="slash"
            paletteOptions={SLASH_COMMANDS.filter((c) => c.cmd.startsWith("/cl"))}
            paletteIndex={0}
            onContentChange={() => {}}
            onSubmitText={() => {}}
            onSelectPalette={(cmd) => {
              if (cmd === "/clear") setEntries([])
            }}
          />
        </box>
      )
    }

    const setup = await testRender(<ClearHarness />, { width: 100, height: 28 })
    try {
      await setup.renderOnce()
      const beforeFrame = setup.captureCharFrame()
      expect(beforeFrame).toContain("Hello before clear")
      expect(beforeFrame).toContain("/clear")
      expect(beforeFrame).not.toContain("Ready.")

      act(() => {
        clearFn()
      })
      await setup.renderOnce()
      const afterFrame = setup.captureCharFrame()
      expect(afterFrame).toContain("Ready.")
      expect(afterFrame).not.toContain("Hello before clear")
    } finally {
      setup.renderer.destroy()
    }
  })
})
