/** @jsxImportSource @opentui/react */
import type { TextareaRenderable } from "@opentui/core"
import { useKeyboard, usePaste, useRenderer } from "@opentui/react"
import { testRender } from "@opentui/react/test-utils"
import { describe, expect, spyOn, test } from "bun:test"
import { act, useMemo, useState } from "react"
import { DaemonClient } from "../src/client/daemon-client"
import type { McpState, McpTrustRequest, PendingApproval, SkillsState, TimelineEntry } from "../src/client/protocol"
import { nextPermissionMode, PERMISSION_MODE_CYCLE } from "../src/client/protocol"
import { ConfigModal } from "../src/components/ConfigModal"
import { DiffApprovalModal, McpTrustModal, getApprovalOptionCount } from "../src/components/DiffApprovalModal"
import { HelpOverlay } from "../src/components/HelpOverlay"
import { McpPanel } from "../src/components/McpPanel"
import { PromptBox } from "../src/components/PromptBox"
import { SkillsPanel } from "../src/components/SkillsPanel"
import { WorkspaceHeader } from "../src/components/WorkspaceHeader"
import { StatusBar } from "../src/components/StatusBar"
import { createTuiSyntaxStyle } from "../src/components/theme"
import { type PtcViewMode, Timeline } from "../src/components/Timeline"
import { App, SLASH_COMMANDS } from "../src/index"

describe("TUI layout, ConfigModal, and multiline PromptBox", () => {
  test("1. ConfigModal preserves API Key field and PromptBox layout stays intact with long timeline", async () => {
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
          <box flexDirection="row" flexGrow={1} flexBasis={0} minHeight={0}>
            <box flexDirection="column" flexGrow={1} flexBasis={0} minHeight={0} minWidth={0}>
              <Timeline
                entries={entries}
                ptcViewMode="summary"
                thinkingExpanded={false}
                syntaxStyle={syntaxStyle}
              />
            </box>
          </box>
          <ConfigModal
            config={{
              base_url: "https://api.openai.com/v1",
              model: "gpt-5.2-codex",
              has_api_key: false,
              api_key_masked: "",
            }}
            onClose={() => {}}
            onSave={() => {}}
          />
          <PromptBox
            textareaRef={textareaRef}
            focused={false}
            streaming={false}
            pasteChips={[]}
            paletteMode={null}
            paletteOptions={[]}
            paletteIndex={0}
            onContentChange={() => {}}
            onSubmitText={() => {}}
            onSelectPalette={() => {}}
          />
          <StatusBar
            connState="connected"
            varsCount={0}
            bgRunningCount={0}
            skillsCount={0}
            mode="ask"
            ctxPercent={32}
            width={100}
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
      expect(frame).toContain("API Key:")
      expect(frame).not.toContain("Model:")
      expect(frame).not.toContain("Effort:")
      expect(frame).toContain("sk-...")
      expect(frame).toContain("❯ q")

      const statusLine = lines.find((l) => l.includes("● Ask"))
      expect(statusLine).toBeDefined()
      expect(statusLine).toContain("● Ask")
      expect(statusLine).toContain("32%")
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
            pasteChips={[]}
            paletteMode={null}
            paletteOptions={[]}
            paletteIndex={0}
            onContentChange={() => {}}
            onSubmitText={() => {}}
            onSelectPalette={() => {}}
          />
          <StatusBar
            connState="connected"
            varsCount={0}
            bgRunningCount={0}
            skillsCount={0}
            mode="ask"
            ctxPercent={10}
            width={100}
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
      expect(asciiFrame).toContain("❯ q")
      // Claude Code style: top and bottom hairlines without side walls
      expect(asciiLines.some((l) => l.startsWith("───"))).toBe(true)
      expect(asciiFrame).not.toContain("│ ❯")
      const statusLine = asciiLines.find((l) => l.includes("● Ask"))
      expect(statusLine).toBeDefined()
      expect(statusLine).toContain("● Ask")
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
      const [pasteChips, setPasteChips] = useState<Array<{ id: number; lines: number; bytes: number; text: string }>>([])
      setShowConfigFn = setShowConfig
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
          {showConfig && <ConfigModal
            config={{
              base_url: "https://api.openai.com/v1",
              model: "gpt-5.2-codex",
              has_api_key: false,
              api_key_masked: "",
            }}
            onClose={() => {}}
            onSave={(draft) => { latestApiKey = draft.api_key ?? "" }}
          />}
          <PromptBox
            textareaRef={textareaRef}
            focused={promptFocused}
            streaming={false}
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
      expect(setup.captureCharFrame()).not.toContain("sk-test-secret")
      act(() => setup.mockInput.pressEnter())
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

  test("pasted image can be removed or sent without a caption", async () => {
    const url = "data:image/png;base64,iVBORw0KGgo="
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
      this["setState"]("connected")
    })
    const send = spyOn(DaemonClient.prototype, "send").mockImplementation(() => {})
    const setup = await testRender(<App />, { width: 100, height: 32 })
    try {
      await setup.renderOnce()
      const paste = async () => {
        await act(async () => { await setup.mockInput.pasteBracketedText(url) })
        await setup.renderOnce()
      }
      await paste()
      expect(setup.captureCharFrame()).toContain("[Image #1: 8B]")
      expect(setup.captureCharFrame()).not.toContain("base64")
      act(() => setup.mockInput.pressBackspace())
      await setup.renderOnce()
      expect(setup.captureCharFrame()).not.toContain("[Image #1")
      await paste()
      act(() => setup.mockInput.pressEnter())
      expect(send.mock.calls).toContainEqual(["prompt.submit", { text: "", images: [url] }])
    } finally {
      setup.renderer.destroy()
      send.mockRestore()
      connect.mockRestore()
    }
  })

  test("/loop is discoverable and submits a fixed loop from the prompt", async () => {
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async () => {})
    const send = spyOn(DaemonClient.prototype, "send").mockImplementation(() => {})
    const setup = await testRender(<App />, { width: 100, height: 24 })
    try {
      await setup.renderOnce()
      await act(async () => { await setup.mockInput.typeText("/loo") })
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("❯ /loop")
      act(() => setup.mockInput.pressTab())
      await act(async () => { await setup.mockInput.typeText("5m check CI") })
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("/loop 5m check CI")
      act(() => setup.mockInput.pressEnter())
      await setup.renderOnce()
      expect(send.mock.calls).toContainEqual(["loop.add", { prompt: "check CI", every_seconds: 300 }])
      await act(async () => { await setup.mockInput.typeText("/loop") })
      act(() => setup.mockInput.pressEnter())
      expect(send.mock.calls).toContainEqual(["loop.add", { prompt: "" }])
    } finally {
      setup.renderer.destroy()
      send.mockRestore()
      connect.mockRestore()
    }
  })

  test("/rlm groups descendants under their parent and shows restored activity", async () => {
    let client!: DaemonClient
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
      client = this
    })
    const ui = await testRender(<App />, { width: 100, height: 28 })
    const node = (name: string, parent: string) => ({ id: `task-${name}`, session_id: name, parent_session_id: parent, name, task: `Inspect ${name}`, status: "done" })
    try {
      await ui.renderOnce()
      const nodes = [node("alpha", "root"), node("beta", "root"), { ...node("leaf", "alpha"), logs: ["restored leaf activity"] }]
      act(() => client["dispatchEvent"]({ type: "rlm.tree_update", session_id: "root", seq: 1, payload: { nodes } }))
      await act(async () => { await ui.mockInput.typeText("/rlm") })
      act(() => ui.mockInput.pressEnter())
      await ui.renderOnce()
      const rows = ui.captureCharFrame().split("\n").filter(line => line.includes("(done"))
      expect(rows.map(line => line.match(/(alpha|beta|leaf) \(done/)?.[1])).toEqual(["alpha", "leaf", "beta"])
      expect(rows[1]!.indexOf("✓")).toBeGreaterThan(rows[0]!.indexOf("✓"))
      act(() => ui.mockInput.pressArrow("down"))
      act(() => ui.mockInput.pressEnter())
      await ui.renderOnce()
      expect(ui.captureCharFrame()).toContain("restored leaf activity")
    } finally {
      await act(async () => ui.renderer.destroy())
      connect.mockRestore()
    }
  })

  test.each([
    { width: 120, height: 40, visible: 8 },
    { width: 46, height: 18, visible: 8 },
    { width: 46, height: 16, visible: 6 },
  ])("slash commands stay below the prompt and scroll in aligned rows at $width x $height", async ({ width, height, visible }) => {
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async () => {})
    const setup = await testRender(<App />, { width, height })
    try {
      await setup.renderOnce()
      await act(async () => { await setup.mockInput.typeText("/") })
      await setup.renderOnce()
      const rows = setup.captureCharFrame().split("\n")
      const prompt = rows.findIndex((row) => row.includes("❯ /"))
      const first = rows.findIndex((row) => row.includes("❯ /config"))
      expect(prompt).toBeGreaterThanOrEqual(0)
      expect(first).toBeGreaterThan(prompt)
      expect(rows[first]).toContain("Configure")
      expect(rows[first]?.indexOf("Configure")).toBe(rows[first + 1]?.indexOf("Browse"))
      expect(rows[first + visible]).toContain(`↓ ${SLASH_COMMANDS.length - visible} more`)
      act(() => setup.mockInput.pressArrow("up"))
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("❯ /detach")
      await act(async () => { await setup.mockInput.typeText("mod") })
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("❯ /models")
      expect(setup.captureCharFrame()).not.toContain(" more")
    } finally {
      await act(async () => setup.renderer.destroy())
      connect.mockRestore()
    }
  })

  test("resizing a live conversation keeps workspace, draft, variables and permission state visible", async () => {
    let client!: DaemonClient
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
      client = this
    })
    const requestVars = spyOn(DaemonClient.prototype, "requestVars").mockImplementation(() => {})
    const setup = await testRender(<App />, { width: 160, height: 36 })
    const emit = (type: string, payload: Record<string, unknown>, seq = 1) => {
      client["dispatchEvent"]({ type, payload, seq, session_id: null })
    }
    const workspace = "/work/很长的工作区路径/项目"
    try {
      await setup.renderOnce()
      act(() => {
        emit("session.snapshot", {
          workspace, model: "vendor/coding-model-with-a-long-name", mode: "auto_edit",
          sandbox: "unavailable", skills_total: 120, skills_model_visible: 8, mcp_ready: 1, mcp_enabled: 2,
          history_bytes: 70, compact_threshold: 100,
        })
        client["setState"]("reconnecting")
        for (let i = 0; i < 40; i++) emit("user.message", { text: `Turn ${i}` }, i)
        emit("vars.snapshot", { vars: [{ name: "records", type: "list", size: "1KB", preview: "[1, 2, 3]" }] })
      })
      await act(async () => { await setup.mockInput.typeText("/vars") })
      act(() => setup.mockInput.pressEnter())
      await act(async () => { await setup.mockInput.typeText("draft") })
      for (const [width, height] of [[160, 36], [80, 24], [40, 16], [110, 24]] as const) {
        act(() => setup.resize(width, height))
        await setup.renderOnce()
        const frame = setup.captureCharFrame()
        const rows = frame.trimEnd().split("\n")
        expect(rows[0]).toContain("◆ pylon")
        expect(rows[0]).toContain(width === 40 ? "项目" : workspace)
        expect(rows[1]).not.toContain("with-a-long-name")
        expect(frame).toContain("Turn 39")
        expect(frame).toContain("records")
        expect(frame).toContain("[1, 2, 3]")
        const drawer = rows.findIndex((row) => row.includes("Python · 1 变量"))
        const latest = rows.findIndex((row) => row.includes("Turn 39"))
        if (width < 100) expect(drawer).toBeGreaterThan(latest)
        else expect(rows[drawer]?.indexOf("Python · 1 变量")).toBeGreaterThanOrEqual(width - 30)
        expect(rows.findIndex((row) => row.includes("❯ draft"))).toBeGreaterThan(drawer)
        const footer = rows.slice(-2).join("\n")
        expect(footer).toContain("● Auto-Edit")
        expect(footer).toContain(width < 90 ? "!sbx" : "无沙箱")
        expect(footer).toContain("重连中")
        expect(footer).toContain("70% ctx")
      }
    } finally {
      setup.renderer.destroy()
      requestVars.mockRestore()
      connect.mockRestore()
    }
  })

  test("short terminal keeps help dismissible and long approval choices on screen", async () => {
    let client!: DaemonClient
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
      client = this
    })
    const setup = await testRender(<App />, { width: 40, height: 16 })
    try {
      await setup.renderOnce()
      await act(async () => { await setup.mockInput.typeText("?") })
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("Esc / ? 关闭")
      expect(setup.captureCharFrame()).toContain("❯ 输入任务")
      await act(async () => { await setup.mockInput.typeText("?") })
      act(() => client["dispatchEvent"]({
        type: "approval.request", session_id: null, seq: 1,
        payload: { call_id: "long-cell", kind: "ptc.exec", command: "print(42)\n".repeat(40) },
      }))
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("❯ 1. 运行此 Python 单元")
      await act(async () => { await setup.mockInput.typeText("e") })
      act(() => setup.mockInput.pressArrow("down"))
      await setup.renderOnce()
      const frame = setup.captureCharFrame()
      expect(frame).toContain("Python cell")
      expect(frame).toContain("❯ 2.")
      expect(frame).toContain("拒绝，并告诉 pylon 怎么改")
      expect(frame).toContain("e 收起")
      expect(frame.trimEnd().split("\n").at(-1)).toContain("● Ask")
    } finally {
      setup.renderer.destroy()
      connect.mockRestore()
    }
  })

  test("/config saves only credentials and /models selects a provider model", async () => {
    let client!: DaemonClient
    const snapshot = { model: "saved-model", base_url: "https://saved.example", reasoning_effort: "xhigh" }
    const emit = (type: string, payload: Record<string, unknown>) => {
      client["dispatchEvent"]({ type, payload, seq: 1, session_id: null })
    }
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
      client = this
      client["setState"]("connected")
    })
    const send = spyOn(DaemonClient.prototype, "send").mockImplementation((type) => {
      if (type === "config.get" || type === "config.set") emit("config.snapshot", snapshot)
    })
    const requests = () => send.mock.calls.filter(([type]) => type === "config.models.list").map(([, payload]) => payload!)
    const setup = await testRender(<App />, { width: 100, height: 32 })
    const keys = setup.mockInput
    async function input(action: () => void | Promise<void>) {
      await act(async () => { await action() })
      await setup.renderOnce()
    }
    try {
      await setup.renderOnce()
      await input(() => keys.typeText("/config"))
      await input(() => keys.pressEnter())
      expect(requests()).toHaveLength(0)
      await input(() => keys.typeText("draft-key"))
      await input(() => keys.pressTab({ shift: true }))
      await input(() => keys.typeText("https://draft.example"))
      expect(setup.captureCharFrame()).not.toContain("draft-key")
      await input(() => keys.pressEnter())
      expect(send.mock.calls.filter(([type]) => type === "config.set")).toEqual([["config.set", {
        base_url: "https://draft.example", api_key: "draft-key",
      }]])
      await input(() => keys.typeText("/conf"))
      await input(() => keys.pressTab())
      expect(setup.captureCharFrame()).toContain("API Config (/config)")
      expect(requests()).toHaveLength(0)
      await input(async () => {
        keys.pressEscape()
        await Bun.sleep(60)
      })
      expect(setup.captureCharFrame()).not.toContain("API Config (/config)")
      await input(() => keys.typeText("/models"))
      await input(() => keys.pressEnter())
      const modelRequest = requests().at(-1)!
      const catalog = ["alpha", ...Array.from({ length: 15 }, (_, i) => `model-${i}`)]
      await input(() => emit("config.models.result", {
        request_id: modelRequest.request_id, models: catalog, reasoning_levels: { alpha: ["max", "ultra"], "model-0": [] },
      }))
      const picker = setup.captureCharFrame()
      expect(picker).toContain("Select model")
      expect(picker).toContain("↓")
      expect(picker).not.toContain("API Key")
      expect(picker).not.toContain("model-14")
      await input(() => keys.pressArrow("up"))
      expect(setup.captureCharFrame()).toContain("model-14")
      await input(() => keys.pressArrow("down"))
      await input(() => keys.pressArrow("down"))
      expect(setup.captureCharFrame()).toContain("Effort: default")
      await input(() => keys.pressArrow("right"))
      expect(setup.captureCharFrame()).toContain("Effort: max")
      await input(() => keys.pressArrow("right"))
      expect(setup.captureCharFrame()).toContain("Effort: ultra")
      await input(() => keys.pressArrow("down"))
      expect(setup.captureCharFrame()).not.toContain("Effort:")
      await input(() => keys.pressArrow("up"))
      await input(() => keys.pressEnter())
      expect(send.mock.calls.filter(([type]) => type === "config.set").at(-1)?.[1]).toEqual({ model: "alpha", reasoning_effort: "ultra" })
    } finally {
      setup.renderer.destroy()
      send.mockRestore()
      connect.mockRestore()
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
              ptcViewMode="summary"
              thinkingExpanded={false}
              syntaxStyle={syntaxStyle}
            />
          </box>
          <HelpOverlay visible />
          <PromptBox
            textareaRef={textareaRef}
            focused
            streaming={false}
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

  test("5. Timeline displays ● Python steps by default, previews single-step stdout, and cycles code/summary", async () => {
    let setModeFn: (m: PtcViewMode | undefined) => void = () => {}

    const entries: TimelineEntry[] = [
      { id: "u-1", kind: "user", text: "分析仓库" },
      { id: "th-1", kind: "thinking", text: "Checking README and source files" },
      {
        id: "ptc-1",
        kind: "ptc",
        execId: "exec-1a216585b7c-1",
        code: 'readme = fs.read("README.md")\nprint(len(readme))',
        stdout: "2400",
        error: "",
        truncated: false,
        durationMs: 4,
        ok: true,
      },
      {
        id: "ptc-2",
        kind: "ptc",
        execId: "exec-1a216586cd1-2",
        code: 'files = search.glob("src/**/*.tsx")\nprint(len(files))',
        stdout: "12",
        error: "",
        truncated: false,
        durationMs: 34,
        ok: true,
      },
      {
        id: "ptc-3",
        kind: "ptc",
        execId: "exec-1a216587afa-3",
        code: 'sh.run("python3 -m unittest")',
        stdout: "",
        error: "AssertionError: failed at rpc.py:118",
        truncated: false,
        durationMs: 180,
        ok: false,
      },
    ]

    function PtcHarness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      const [mode, setMode] = useState<PtcViewMode | undefined>(undefined)
      setModeFn = setMode
      return (
        <box flexDirection="column" height="100%">
          <Timeline
            entries={entries}
            ptcViewMode={mode}
            thinkingExpanded={false}
            syntaxStyle={syntaxStyle}
          />
        </box>
      )
    }

    const setup = await testRender(<PtcHarness />, { width: 110, height: 24 })
    try {
      await setup.renderOnce()
      const stepsFrame = setup.captureCharFrame()
      expect(stepsFrame).toContain("● Python (3 steps · 218ms)")
      expect(stepsFrame).toContain('fs.read("README.md")')
      expect(stepsFrame).toContain('search.glob("src/**/*.tsx")')
      expect(stepsFrame).toContain("AssertionError: failed at rpc.py:118")
      expect(stepsFrame).not.toContain("exec-1a216585b7c-1")

      act(() => setModeFn("code"))
      await setup.renderOnce()
      const codeFrame = setup.captureCharFrame()
      expect(codeFrame).toContain('readme = fs.read("README.md")')
      expect(codeFrame).toContain("out ▸ 2400")
      expect(codeFrame).toContain("(ctrl+o to fold)")

      act(() => setModeFn("summary"))
      await setup.renderOnce()
      const summaryFrame = setup.captureCharFrame()
      expect(summaryFrame).toContain("Python · Thought, read 1 file, searched 1 time, ran 1 command")
      expect(summaryFrame).toContain("(ctrl+o to expand)")
      expect(summaryFrame).toContain("AssertionError: failed at rpc.py:118")
      expect(summaryFrame).not.toContain("exec-1a216585b7c-1")
    } finally {
      setup.renderer.destroy()
    }

    function SinglePtcHarness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <box flexDirection="column" height="100%">
          <Timeline
            entries={[
              {
                id: "ptc-single",
                kind: "ptc",
                execId: "exec-single",
                code: "x = 42\nprint(x)",
                stdout: "42\n",
                error: "",
                truncated: false,
                durationMs: 2,
                ok: true,
              },
            ]}
            thinkingExpanded={false}
            syntaxStyle={syntaxStyle}
          />
        </box>
      )
    }

    const setupSingle = await testRender(<SinglePtcHarness />, { width: 100, height: 12 })
    try {
      await setupSingle.renderOnce()
      const singleFrame = setupSingle.captureCharFrame()
      expect(singleFrame).toContain("● Python (1 step · 2ms)")
      expect(singleFrame).toContain("x = 42")
      expect(singleFrame).toContain("⎿ 42")
    } finally {
      setupSingle.renderer.destroy()
    }
  })

  test("Python stdout previews clip wrapped rows and Ctrl+O reveals the full output", async () => {
    let client!: DaemonClient
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
      client = this
    })
    const setup = await testRender(<App />, { width: 64, height: 32 })
    let seq = 0
    const emit = (type: string, payload: Record<string, unknown>) => {
      act(() => client["dispatchEvent"]({ type, payload, seq: ++seq, session_id: null }))
    }
    const toggleView = () => act(() => setup.mockInput.pressKey("o", { ctrl: true }))
    const outputRows = () => setup.captureCharFrame().split("\n").filter(row => /结果|END/.test(row))
    try {
      emit("ptc.exec_start", { id: "wrap", code: "print(results)" })
      emit("ptc.stdout_delta", { id: "wrap", chunk: `START ${"结果 ".repeat(120)}END` })
      await setup.renderOnce()
      expect(outputRows()).toHaveLength(4)
      expect(setup.captureCharFrame()).toContain("END")

      toggleView()
      await setup.renderOnce()
      expect(outputRows().length).toBeGreaterThan(4)
      expect(setup.captureCharFrame()).toContain("START")
      expect(setup.captureCharFrame()).toContain("END")

      toggleView()
      await setup.renderOnce()
      expect(outputRows()).toHaveLength(4)
      expect(setup.captureCharFrame()).toContain("END")

      emit("ptc.exec_end", { id: "wrap", ok: true })
      toggleView()
      await setup.renderOnce()
      expect(outputRows()).toHaveLength(4)
      expect(setup.captureCharFrame()).toContain("⎿ START")
      expect(setup.captureCharFrame()).not.toContain("END")

      act(() => setup.resize(100, 24))
      await setup.renderOnce()
      expect(outputRows()).toHaveLength(4)
      toggleView()
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("END")
    } finally {
      await act(async () => setup.renderer.destroy())
      connect.mockRestore()
    }
  })

  test("clicking a timeline disclosure expands just that block and the prompt keeps its draft", async () => {
    let client!: DaemonClient
    const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
      client = this
    })
    const setup = await testRender(<App />, { width: 110, height: 55 })
    let seq = 0
    const emit = (type: string, payload: Record<string, unknown>) => {
      client["dispatchEvent"]({ type, payload, seq: ++seq, session_id: null })
    }
    const position = (label: string) => {
      const rows = setup.captureCharFrame().split("\n")
      const y = rows.findIndex(row => row.includes(label))
      expect(y).toBeGreaterThanOrEqual(0)
      return [rows[y]!.indexOf(label), y] as const
    }
    const click = async (label: string) => {
      await act(async () => { await setup.mockMouse.click(...position(label)) })
      await setup.renderOnce()
    }
    try {
      act(() => {
        emit("llm.reasoning_delta", { delta: "Inspect the files\nDetailed reasoning" })
        for (const id of ["first", "second"]) {
          emit("ptc.exec_end", { id, ok: true, code: `print('${id}')`, stdout: `${id} output\n2\n3\n${id} tail` })
          if (id === "second") emit("ptc.exec_end", { id: "third", ok: true, code: "print('third')", stdout: "third tail" })
          emit("user.message", { text: `After ${id}` })
        }
        emit("shell.exec_end", { id: "shell", command: "seq 11", stdout: "row\n".repeat(10) + "shell tail" })
        emit("mcp.call_end", { id: "lookup", server: "docs", tool: "lookup", ok: true, args_summary: "argument ".repeat(18) + "MCP tail" })
      })
      await act(async () => { await setup.mockInput.typeText("draft") })
      await setup.renderOnce()
      const [x, y] = position("first output")
      await act(async () => { await setup.mockMouse.drag(x, y, x + 5, y) })
      await setup.renderOnce()
      expect(setup.captureCharFrame()).not.toContain("first tail")
      await click("first output")
      expect(setup.captureCharFrame()).toContain("first tail")
      expect(setup.captureCharFrame()).not.toContain("second tail")
      await click("print('first')")
      expect(setup.captureCharFrame()).not.toContain("first tail")

      await click("Thought · Inspect")
      expect(setup.captureCharFrame()).toContain("Detailed reasoning")
      await click("▾ Thought")
      expect(setup.captureCharFrame()).not.toContain("Detailed reasoning")
      await click("+1 lines, ctrl+o")
      expect(setup.captureCharFrame()).toContain("shell tail")
      await click("! seq 11")
      expect(setup.captureCharFrame()).not.toContain("shell tail")

      await click("mcp.docs.lookup")
      expect(setup.captureCharFrame()).toContain("MCP tail")
      await click("args: argument")
      expect(setup.captureCharFrame()).not.toContain("MCP tail")

      await click("print('second')")
      expect(setup.captureCharFrame()).toContain("second tail")
      expect(setup.captureCharFrame()).not.toContain("third tail")
      act(() => setup.mockInput.pressKey("o", { ctrl: true }))
      await setup.renderOnce()
      expect(setup.captureCharFrame()).toContain("first tail")
      expect(setup.captureCharFrame()).toContain("second tail")
      act(() => setup.mockInput.pressKey("o", { ctrl: true }))
      await setup.renderOnce()
      await click("Python · Thought")
      expect(setup.captureCharFrame()).toContain("first tail")
      expect(setup.captureCharFrame()).not.toContain("second tail")
      await click("print('first')")
      expect(setup.captureCharFrame()).toContain("Python · Thought")
      await act(async () => { await setup.mockInput.typeText("!") })
      expect(setup.renderer.currentFocusedRenderable).toHaveProperty("plainText", "draft!")
    } finally {
      await act(async () => setup.renderer.destroy())
      connect.mockRestore()
    }
  })

  test("6. StatusBar groups permission, connection, and runtime indicators", async () => {
    const setupIdle = await testRender(
      <StatusBar
        connState="connected"
        varsCount={3}
        bgRunningCount={0}
        skillsCount={0}
        mode="ask"
        ctxPercent={14}
        width={110}
      />,
      { width: 110, height: 3 },
    )
    try {
      await setupIdle.renderOnce()
      const idleFrame = setupIdle.captureCharFrame()
      expect(idleFrame).toContain("14%")
      expect(idleFrame).toContain("py 3v")
      expect(idleFrame).toContain("● Ask")
      expect(idleFrame).not.toContain("bg")
      expect(idleFrame).not.toContain("skills")
    } finally {
      setupIdle.renderer.destroy()
    }

    const setupActive = await testRender(
      <StatusBar
        connState="reconnecting"
        varsCount={5}
        bgRunningCount={2}
        skillsCount={3}
        mode="auto_edit"
        ctxPercent={38}
        width={110}
      />,
      { width: 110, height: 3 },
    )
    try {
      await setupActive.renderOnce()
      const activeFrame = setupActive.captureCharFrame()
      expect(activeFrame).toContain("● Auto-Edit")
      expect(activeFrame).toContain("⟳ 重连中")
      expect(activeFrame).toContain("⟳ 2 bg")
      expect(activeFrame).toContain("✦ 3 skills")
    } finally {
      setupActive.renderer.destroy()
    }

    const setupNoSandbox = await testRender(
      <StatusBar
        connState="connected"
        varsCount={0}
        bgRunningCount={0}
        skillsCount={0}
        mode="plan"
        sandbox="unavailable"
        ctxPercent={0}
        width={110}
      />,
      { width: 110, height: 3 },
    )
    try {
      await setupNoSandbox.renderOnce()
      const frame = setupNoSandbox.captureCharFrame()
      expect(frame).toContain("● Plan")
      expect(frame).toContain("无沙箱")
    } finally {
      setupNoSandbox.renderer.destroy()
    }

    const setupFull = await testRender(
      <StatusBar
        connState="connected"
        varsCount={0}
        bgRunningCount={0}
        skillsCount={0}
        mode="full_access"
        sandbox="unavailable"
        ctxPercent={0}
        width={110}
      />,
      { width: 110, height: 3 },
    )
    try {
      await setupFull.renderOnce()
      const frame = setupFull.captureCharFrame()
      expect(frame).toContain("● Full Access")
      // Full access never has a sandbox, so there is nothing to warn about.
      expect(frame).not.toContain("无沙箱")
    } finally {
      setupFull.renderer.destroy()
    }
    expect(PERMISSION_MODE_CYCLE.map((m) => nextPermissionMode(m))).toEqual(["auto_edit", "plan", "auto", "full_access", "ask"])
  })

  test("7. DiffApprovalModal renders Claude Code-style numbered options, split diff, shell prompt, and inline reject reason", async () => {
    const editItem = {
      call_id: "c1",
      session_id: "s1",
      kind: "edit.replace",
      path: "python/ptc_worker/rpc.py",
      diff: "@@ -115,2 +115,2 @@\n-    raise TimeoutError()\n+    raise HostCallCancelled()",
      command: "",
      outside_workspace: false,
      escalate: false,
      justification: "",
    }

    function EditHarness({
      selectedChoice = 0,
      diffView = "unified",
      rejectMode = false,
      rejectReason = "",
    }: {
      selectedChoice?: 0 | 1 | 2
      diffView?: "unified" | "split"
      rejectMode?: boolean
      rejectReason?: string
    }) {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <DiffApprovalModal
          queue={[editItem]}
          diffView={diffView}
          selectedChoice={selectedChoice}
          rejectMode={rejectMode}
          rejectReason={rejectReason}
          syntaxStyle={syntaxStyle}
        />
      )
    }

    const setupEdit = await testRender(<EditHarness selectedChoice={1} diffView="split" />, {
      width: 100,
      height: 20,
    })
    try {
      await setupEdit.renderOnce()
      const frame = setupEdit.captureCharFrame()
      expect(frame).toContain("Edit file")
      expect(frame).toContain("python/ptc_worker/rpc.py")
      expect(frame).toContain("1. 允许本次修改")
      expect(frame).toContain("❯ 2.")
      expect(frame).toContain("本会话自动允许编辑工作区文件")
      expect(frame).toContain("3.")
      expect(frame).toContain("切换单栏")
    } finally {
      setupEdit.renderer.destroy()
    }

    const setupReject = await testRender(
      <EditHarness rejectMode rejectReason="请保留兼容性" />,
      { width: 100, height: 20 },
    )
    try {
      await setupReject.renderOnce()
      const frame = setupReject.captureCharFrame()
      expect(frame).toContain("❯ 3. 告诉 pylon 怎么改: 请保留兼容性")
      expect(frame).toContain("Enter 发送理由")
    } finally {
      setupReject.renderer.destroy()
    }

    function ShellHarness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <DiffApprovalModal
          queue={[
            {
              call_id: "c2",
              session_id: "s1",
              kind: "sh.run",
              path: ".",
              diff: "",
              command: "bun run test:zig",
              outside_workspace: false,
              escalate: false,
              justification: "",
            },
          ]}
          diffView="unified"
          selectedChoice={0}
          rejectMode={false}
          rejectReason=""
          syntaxStyle={syntaxStyle}
        />
      )
    }

    const setupShell = await testRender(<ShellHarness />, { width: 100, height: 18 })
    try {
      await setupShell.renderOnce()
      const frame = setupShell.captureCharFrame()
      expect(frame).toContain("Bash command")
      expect(frame).toContain("$ bun run test:zig")
      expect(frame).toContain("❯ 1.")
      expect(frame).toContain("允许运行一次")
      expect(frame).toContain("2.")
      expect(frame).toContain("始终允许此精确命令")
    } finally {
      setupShell.renderer.destroy()
    }

    function QueueHarness({ item }: { item: PendingApproval }) {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <DiffApprovalModal
          queue={[item]}
          diffView="unified"
          selectedChoice={0}
          rejectMode={false}
          rejectReason=""
          syntaxStyle={syntaxStyle}
        />
      )
    }

    const escalation: PendingApproval = {
      call_id: "c3",
      session_id: "s1",
      kind: "sh.run",
      path: ".",
      diff: "",
      command: "git commit -am wip",
      outside_workspace: false,
      escalate: true,
      justification: "the sandbox keeps .git read-only",
    }
    const setupEscalate = await testRender(<QueueHarness item={escalation} />, { width: 100, height: 18 })
    try {
      await setupEscalate.renderOnce()
      const frame = setupEscalate.captureCharFrame()
      expect(frame).toContain("Bash command · 沙箱外")
      expect(frame).toContain("理由: the sandbox keeps .git read-only")
      expect(frame).toContain("允许在沙箱外运行一次")
    } finally {
      setupEscalate.renderer.destroy()
    }

    const cell: PendingApproval = {
      call_id: "c4",
      session_id: "s1",
      kind: "ptc.exec",
      path: "",
      diff: "",
      command: "import shutil\nshutil.rmtree('build')",
      outside_workspace: false,
      escalate: false,
      justification: "",
    }
    expect(getApprovalOptionCount(cell)).toBe(3)
    const setupCell = await testRender(<QueueHarness item={cell} />, { width: 100, height: 18 })
    try {
      await setupCell.renderOnce()
      const frame = setupCell.captureCharFrame()
      expect(frame).toContain("Python cell")
      expect(frame).toContain("shutil.rmtree('build')")
      expect(frame).toContain("没有沙箱保护")
      expect(frame).toContain("本会话不再询问 Python 单元")
    } finally {
      setupCell.renderer.destroy()
    }

    const autoCell: PendingApproval = {
      ...cell,
      call_id: "c5",
      review_fallback: true,
    }
    expect(getApprovalOptionCount(autoCell)).toBe(2)
    const setupAutoCell = await testRender(<QueueHarness item={autoCell} />, { width: 100, height: 18 })
    try {
      await setupAutoCell.renderOnce()
      const frame = setupAutoCell.captureCharFrame()
      expect(frame).toContain("Python cell · 自动审查降级")
      expect(frame).toContain("自动审查未放行")
      expect(frame).toContain("允许本次并恢复自动审查")
      expect(frame).not.toContain("本会话不再询问 Python 单元")
    } finally {
      setupAutoCell.renderer.destroy()
    }

    // In auto mode an escalated command reaches the user only when the reviewer gave no decision.
    const autoEscalation: PendingApproval = { ...escalation, call_id: "c6", review_fallback: true }
    expect(getApprovalOptionCount(autoEscalation)).toBe(2)
    const setupAutoEscalation = await testRender(<QueueHarness item={autoEscalation} />, { width: 100, height: 18 })
    try {
      await setupAutoEscalation.renderOnce()
      const frame = setupAutoEscalation.captureCharFrame()
      expect(frame).toContain("Bash command · 沙箱外 · 自动审查降级")
      expect(frame).toContain("自动审查未放行，是否允许此命令在沙箱外运行？")
      expect(frame).toContain("允许本次并恢复自动审查")
      expect(frame).not.toContain("始终允许此精确命令")
    } finally {
      setupAutoEscalation.renderer.destroy()
    }

    // Outside-workspace and protected .git writes never offer "always allow workspace edits".
    const outsideWrite: PendingApproval = {
      call_id: "c7",
      session_id: "s1",
      kind: "fs.write",
      path: "/tmp/outside.txt",
      diff: "--- a/outside.txt\n+++ b/outside.txt\n@@ -0,0 +1,1 @@\n+hi\n",
      command: "",
      outside_workspace: true,
      escalate: true,
      justification: "",
    }
    expect(getApprovalOptionCount(outsideWrite)).toBe(2)
    const setupOutsideWrite = await testRender(<QueueHarness item={outsideWrite} />, { width: 100, height: 18 })
    try {
      await setupOutsideWrite.renderOnce()
      const frame = setupOutsideWrite.captureCharFrame()
      expect(frame).toContain("OUTSIDE WORKSPACE")
      expect(frame).toContain("允许本次修改")
      expect(frame).not.toContain("本会话自动允许编辑工作区文件")
    } finally {
      setupOutsideWrite.renderer.destroy()
    }

    const gitWrite: PendingApproval = {
      ...outsideWrite,
      call_id: "c8",
      path: ".git/config",
      outside_workspace: false,
      escalate: true,
    }
    expect(getApprovalOptionCount(gitWrite)).toBe(2)
    const setupGitWrite = await testRender(<QueueHarness item={gitWrite} />, { width: 100, height: 18 })
    try {
      await setupGitWrite.renderOnce()
      const frame = setupGitWrite.captureCharFrame()
      expect(frame).toContain("PROTECTED (.git)")
      expect(frame).toContain("允许本次修改")
      expect(frame).not.toContain("本会话自动允许编辑工作区文件")
    } finally {
      setupGitWrite.renderer.destroy()
    }

    // Long Python cells support expanding the full code preview.
    const longCell: PendingApproval = {
      ...cell,
      call_id: "c9",
      command: Array.from({ length: 15 }, (_, i) => `line_${i + 1} = ${i + 1}`).join("\n"),
    }
    function LongCellHarness({ expanded }: { expanded: boolean }) {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <DiffApprovalModal
          queue={[longCell]}
          diffView="unified"
          selectedChoice={0}
          cellExpanded={expanded}
          rejectMode={false}
          rejectReason=""
          syntaxStyle={syntaxStyle}
        />
      )
    }
    const setupCollapsed = await testRender(<LongCellHarness expanded={false} />, { width: 100, height: 26 })
    try {
      await setupCollapsed.renderOnce()
      const frame = setupCollapsed.captureCharFrame()
      expect(frame).toContain("more lines · 按 e 展开全文")
      expect(frame).not.toContain("line_15 = 15")
    } finally {
      setupCollapsed.renderer.destroy()
    }
    const setupExpanded = await testRender(<LongCellHarness expanded />, { width: 100, height: 32 })
    try {
      await setupExpanded.renderOnce()
      const frame = setupExpanded.captureCharFrame()
      expect(frame).toContain("line_15 = 15")
      expect(frame).toContain("e 收起")
    } finally {
      setupExpanded.renderer.destroy()
    }
  })

  test("8. Workspace header precedes the aligned conversation and prompt", async () => {
    const textareaRef: { current: TextareaRenderable | null } = { current: null }
    const md = [
      "pylon 是一个自研终端编程 Agent：",
      "",
      "**核心特点**",
      "",
      "- zig/ - daemon",
      "- python/ - REPL",
      "- src/ - OpenTUI",
    ].join("\n")

    function ClaudeHarness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <box flexDirection="column" height="100%">
          <WorkspaceHeader workspace="/tmp/zig-agent" modelName="bytedance/gpt-6.1-sol" />
          <Timeline
            entries={[{ id: "a-cc", kind: "assistant", text: md }]}
            ptcViewMode="summary"
            thinkingExpanded={false}
            syntaxStyle={syntaxStyle}
          />
          <PromptBox
            textareaRef={textareaRef}
            focused
            streaming={false}
            pasteChips={[]}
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

    const setup = await testRender(<ClaudeHarness />, { width: 90, height: 22 })
    try {
      await setup.renderOnce()
      const frame = setup.captureCharFrame()
      const lines = frame.split("\n").map((l) => l.trimEnd())

      expect(lines[0]).toContain("◆ pylon  /tmp/zig-agent")
      expect(lines[0]).toContain("gpt-6.1-sol")
      expect(frame).not.toContain("bytedance/")

      const bulletLine = lines.find((l) => l.startsWith(" ● pylon 是一个自研终端编程 Agent"))
      expect(bulletLine).toBeDefined()

      const headingLine = lines.find((l) => l.includes("核心特点"))
      expect(headingLine?.startsWith("   核心特点")).toBe(true)

      const list1Idx = lines.findIndex((l) => l.includes("zig/ - daemon"))
      const list2Idx = lines.findIndex((l) => l.includes("python/ - REPL"))
      const list3Idx = lines.findIndex((l) => l.includes("src/ - OpenTUI"))
      expect(list1Idx).toBeGreaterThan(0)
      expect(list2Idx).toBe(list1Idx + 1)
      expect(list3Idx).toBe(list2Idx + 1)

      const ruleLines = lines.filter((l) => l.startsWith("───"))
      expect(ruleLines.length).toBeGreaterThanOrEqual(2)
      expect(frame).not.toContain("│ ❯")
    } finally {
      setup.renderer.destroy()
    }
  })

  test("9. Shell mode: ! enters shell mode on empty prompt, suppresses slash palette, exits on Backspace/Esc, and submits command", async () => {
    const textareaRef: { current: TextareaRenderable | null } = { current: null }
    const submittedShellCmds: string[] = []
    let latestShellMode = false

    function ShellModeHarness() {
      const [shellMode, setShellMode] = useState(false)
      const [paletteMode, setPaletteMode] = useState<"slash" | "file" | null>(null)
      const [paletteQuery, setPaletteQuery] = useState("")
      latestShellMode = shellMode

      const paletteOptions =
        paletteMode === "slash" ? SLASH_COMMANDS.filter((c) => c.cmd.startsWith(paletteQuery)) : []

      useKeyboard((key) => {
        const curVal = textareaRef.current?.plainText ?? ""
        if (key.name === "escape" && shellMode) {
          key.preventDefault()
          setShellMode(false)
          return
        }
        if (!shellMode && !paletteMode && curVal.length === 0 && key.sequence === "!" && !key.ctrl && !key.meta) {
          key.preventDefault()
          setShellMode(true)
          return
        }
        if (shellMode && curVal.length === 0 && key.name === "backspace") {
          key.preventDefault()
          setShellMode(false)
          return
        }
      })

      return (
        <box flexDirection="column" height="100%">
          <box flexGrow={1} flexBasis={0} minHeight={0} />
          <PromptBox
            textareaRef={textareaRef}
            focused
            streaming={false}
            shellMode={shellMode}
            pasteChips={[]}
            paletteMode={paletteMode}
            paletteOptions={paletteOptions}
            paletteIndex={0}
            onContentChange={(val) => {
              if (shellMode) {
                if (paletteMode !== null) setPaletteMode(null)
                return
              }
              if (!val.includes("\n") && !/\s/.test(val) && val.startsWith("/")) {
                setPaletteMode("slash")
                setPaletteQuery(val.trim())
              } else if (paletteMode !== null) {
                setPaletteMode(null)
              }
            }}
            onSubmitText={(raw) => {
              if (shellMode) {
                const cmd = raw.trim()
                textareaRef.current?.clear()
                setPaletteMode(null)
                if (!cmd) return
                setShellMode(false)
                submittedShellCmds.push(cmd)
              }
            }}
            onSelectPalette={() => {}}
          />
          <StatusBar
            connState="connected"
            varsCount={0}
            bgRunningCount={0}
            skillsCount={0}
            mode="ask"
            ctxPercent={5}
            width={100}
            shellMode={shellMode}
          />
        </box>
      )
    }

    const setup = await testRender(<ShellModeHarness />, { width: 100, height: 18 })
    try {
      await setup.renderOnce()
      const initFrame = setup.captureCharFrame()
      expect(initFrame).toContain("❯ ")
      expect(initFrame).not.toContain("! Shell")

      // Typing ! when empty enters shell mode and does NOT insert ! into textarea
      await act(async () => {
        await setup.mockInput.typeText("!")
      })
      await setup.renderOnce()
      expect(latestShellMode).toBe(true)
      expect(textareaRef.current?.plainText).toBe("")
      const shellFrame = setup.captureCharFrame()
      expect(shellFrame).toContain("! ")
      expect(shellFrame).toContain("! Shell")
      expect(shellFrame).toContain("Esc / Backspace 退出")

      // Typing /clear inside shell mode does NOT open slash palette
      await act(async () => {
        await setup.mockInput.typeText("/tmp")
      })
      await setup.renderOnce()
      expect(setup.captureCharFrame()).not.toContain("/ 命令")

      // Backspace when non-empty only deletes chars, keeps shell mode
      act(() => {
        textareaRef.current?.clear()
      })
      await setup.renderOnce()
      expect(latestShellMode).toBe(true)

      // Backspace when empty exits shell mode
      await act(async () => {
        setup.mockInput.pressBackspace()
      })
      await setup.renderOnce()
      expect(latestShellMode).toBe(false)
      expect(setup.captureCharFrame()).not.toContain("! Shell")

      // Typing ! mid-text does NOT enter shell mode
      await act(async () => {
        await setup.mockInput.typeText("hello!")
      })
      await setup.renderOnce()
      expect(latestShellMode).toBe(false)
      expect(textareaRef.current?.plainText).toBe("hello!")

      // Clear, enter shell mode via !, and exit via Esc
      act(() => {
        textareaRef.current?.clear()
      })
      await setup.renderOnce()
      await act(async () => {
        await setup.mockInput.typeText("!")
      })
      await setup.renderOnce()
      expect(latestShellMode).toBe(true)
      await act(async () => {
        setup.mockInput.pressEscape()
        await Bun.sleep(60)
      })
      await setup.renderOnce()
      expect(latestShellMode).toBe(false)

      // Enter shell mode and submit command
      await act(async () => {
        await setup.mockInput.typeText("!")
      })
      await setup.renderOnce()
      await act(async () => {
        await setup.mockInput.typeText("ls -la")
      })
      await setup.renderOnce()
      await act(async () => {
        setup.mockInput.pressEnter()
      })
      await setup.renderOnce()
      expect(latestShellMode).toBe(false)
      expect(submittedShellCmds).toEqual(["ls -la"])
    } finally {
      setup.renderer.destroy()
    }
  })

  test("10. Timeline renders shell entries for running, success, error, cancelled, and Ctrl+O expanded output", async () => {
    let setModeFn: (m: PtcViewMode) => void = () => {}
    const longLines = Array.from({ length: 14 }, (_, i) => `line-${i + 1}`).join("\n")

    const entries: TimelineEntry[] = [
      {
        id: "sh-run",
        kind: "shell",
        execId: "sh-1",
        command: "npm test",
        stdout: "running test 1\n",
        stderr: "",
        exitCode: null,
        durationMs: 0,
        timedOut: false,
        cancelled: false,
        truncated: false,
      },
      {
        id: "sh-ok",
        kind: "shell",
        execId: "sh-2",
        command: "seq 1 14",
        stdout: longLines,
        stderr: "",
        exitCode: 0,
        durationMs: 12,
        timedOut: false,
        cancelled: false,
        truncated: false,
      },
      {
        id: "sh-err",
        kind: "shell",
        execId: "sh-3",
        command: "false-cmd",
        stdout: "",
        stderr: "permission denied",
        exitCode: 1,
        durationMs: 5,
        timedOut: false,
        cancelled: false,
        truncated: false,
      },
      {
        id: "sh-cancel",
        kind: "shell",
        execId: "sh-4",
        command: "sleep 30",
        stdout: "",
        stderr: "",
        exitCode: -9,
        durationMs: 250,
        timedOut: false,
        cancelled: true,
        truncated: false,
      },
    ]

    function ShellTimelineHarness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      const [mode, setMode] = useState<PtcViewMode>("steps")
      setModeFn = setMode
      return (
        <box flexDirection="column" height="100%">
          <Timeline
            entries={entries}
            ptcViewMode={mode}
            thinkingExpanded={false}
            syntaxStyle={syntaxStyle}
          />
        </box>
      )
    }

    const setup = await testRender(<ShellTimelineHarness />, { width: 100, height: 34 })
    try {
      await setup.renderOnce()
      const frame = setup.captureCharFrame()
      expect(frame).toContain("! npm test")
      expect(frame).toContain("running")
      expect(frame).toContain("! seq 1 14")
      expect(frame).toContain("12ms")
      expect(frame).toContain("… (+4 lines, ctrl+o to expand)")
      expect(frame).not.toContain("line-14")
      expect(frame).toContain("! false-cmd")
      expect(frame).toContain("exit 1 · 5ms")
      expect(frame).toContain("permission denied")
      expect(frame).toContain("! sleep 30")
      expect(frame).toContain("✕ interrupted")
      expect(frame).toContain("⎿ (no output)")

      act(() => setModeFn("code"))
      await setup.renderOnce()
      const expanded = setup.captureCharFrame()
      expect(expanded).toContain("line-14")
      expect(expanded).not.toContain("ctrl+o to expand")
    } finally {
      setup.renderer.destroy()
    }
  })

  test("11. Clicking anywhere in the app keeps or restores focus on the prompt textarea without breaking scroll", async () => {
    const textareaRef: { current: TextareaRenderable | null } = { current: null }
    const entries: TimelineEntry[] = Array.from({ length: 18 }, (_, i) => ({
      id: `msg-${i}`,
      kind: "user",
      text: `Timeline message ${i}`,
    }))

    function FocusHarness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      const focusPrompt = () => {
        const ta = textareaRef.current
        if (ta && !ta.isDestroyed && !ta.focused) ta.focus()
      }

      return (
        <box
          flexDirection="column"
          height="100%"
          onMouseDown={(event) => {
            if (event.button !== 0) return
            if (event.target === textareaRef.current) return
            focusPrompt()
          }}
        >
          <box flexDirection="row" flexGrow={1} flexBasis={0} minHeight={0}>
            <box flexDirection="column" flexGrow={1} flexBasis={0} minHeight={0} minWidth={0}>
              <Timeline
                entries={entries}
                ptcViewMode="summary"
                thinkingExpanded={false}
                syntaxStyle={syntaxStyle}
              />
            </box>
          </box>
          <PromptBox
            textareaRef={textareaRef}
            focused
            streaming={false}
            pasteChips={[]}
            paletteMode={null}
            paletteOptions={[]}
            paletteIndex={0}
            onContentChange={() => {}}
            onSubmitText={() => {}}
            onSelectPalette={() => {}}
          />
          <StatusBar
            connState="connected"
            varsCount={0}
            bgRunningCount={0}
            skillsCount={0}
            mode="ask"
            ctxPercent={10}
            width={100}
          />
        </box>
      )
    }

    const setup = await testRender(<FocusHarness />, { width: 100, height: 24 })
    try {
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(true)

      // Clicking inside Timeline must NOT steal focus from textarea
      await act(async () => {
        await setup.mockMouse.click(10, 3)
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(true)

      // Typing still lands in textarea after clicking Timeline
      await act(async () => {
        await setup.mockInput.typeText("abc")
      })
      await setup.renderOnce()
      expect(textareaRef.current?.plainText).toBe("abc")

      // Explicitly blur textarea, then click inside Timeline -> focus restores
      act(() => {
        textareaRef.current?.blur()
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(false)

      await act(async () => {
        await setup.mockMouse.click(10, 3)
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(true)

      // Blur again, then click StatusBar row (y=23) -> focus restores
      act(() => {
        textareaRef.current?.blur()
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(false)

      await act(async () => {
        await setup.mockMouse.click(10, 23)
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(true)

      // Blur again, then click PromptBox prompt glyph area (x=1, y=21) -> focus restores
      act(() => {
        textareaRef.current?.blur()
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(false)

      await act(async () => {
        await setup.mockMouse.click(1, 21)
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(true)

      // Mouse-wheel scroll on Timeline keeps textarea focused
      await act(async () => {
        await setup.mockMouse.scroll(10, 3, "up")
      })
      await setup.renderOnce()
      expect(textareaRef.current?.focused).toBe(true)
    } finally {
      setup.renderer.destroy()
    }
  })

  test("StatusBar, SkillsPanel, McpPanel, MCP Approval & McpTrustModal render cleanly", async () => {
    const skillsState: SkillsState = {
      model_visible: 1,
      total: 2,
      skills_count: 1,
      index_truncated: true,
      diagnostics: ["Duplicate ignored"],
      skills: [
        {
          name: "alpha",
          source: "claude_project",
          dir: "/ws/.claude/skills/alpha",
          path: "/ws/.claude/skills/alpha/SKILL.md",
          description: "Alpha workflow",
          argument_hint: "<tag>",
          context: "fork",
          visibility: "auto",
          visibility_origin: "default",
          valid: true,
          error: null,
          shadowed_by: null,
          body: "Alpha body",
          ignored_fields: [],
        },
        {
          name: "deploy",
          source: "project",
          dir: "/ws/.pylon/skills/deploy",
          path: "/ws/.pylon/skills/deploy/SKILL.md",
          description: "Deploy safely",
          argument_hint: null,
          context: "inline",
          visibility: "manual",
          visibility_origin: "project",
          valid: true,
          error: null,
          shadowed_by: null,
          body: "Deploy body",
          ignored_fields: ["hooks"],
        },
      ],
    }

    const mcpState: McpState = {
      ready: 1,
      enabled: 2,
      failed: 1,
      diagnostics: [],
      servers: [
        {
          name: "sqlite",
          source: "user",
          transport: "stdio",
          status: "ready",
          enabled: true,
          trusted: true,
          trust_pending: false,
          error: null,
          command: "uvx mcp-server-sqlite",
          url: null,
          stderr: "",
          logs: "",
          tools_count: 1,
          tools: [{ name: "read_query", description: "Run SQL SELECT", read_only: true, disabled: false }],
        },
        {
          name: "broken",
          source: "user",
          transport: "stdio",
          status: "failed",
          enabled: true,
          trusted: true,
          trust_pending: false,
          error: "exited 1",
          command: "bad-cmd",
          url: null,
          stderr: "boom on startup",
          logs: "",
          tools_count: 0,
          tools: [],
        },
      ],
    }

    const mcpApproval: PendingApproval = {
      call_id: "appr-mcp-1",
      session_id: "sess-1",
      kind: "mcp.call",
      path: "",
      diff: "",
      command: 'sqlite.write_row({"id": 1})',
      mcp_server: "sqlite",
      mcp_tool: "write_row",
      mcp_description: "Write a row",
      outside_workspace: false,
      escalate: false,
      justification: "",
    }
    expect(getApprovalOptionCount(mcpApproval)).toBe(3)

    const trustReq: McpTrustRequest = {
      server: "proj_db",
      transport: "stdio",
      command: "bun run server.ts --port 3000",
    }

    function Harness() {
      const renderer = useRenderer()
      const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])
      return (
        <box flexDirection="column" height="100%">
          <box flexGrow={1} />
          <SkillsPanel visible skillsState={skillsState} selectedIndex={1} scope="project" expanded />
          <McpPanel visible mcpState={mcpState} selectedIndex={0} expandedTools />
          <DiffApprovalModal
            queue={[mcpApproval]}
            diffView="unified"
            selectedChoice={0}
            rejectMode={false}
            rejectReason=""
            syntaxStyle={syntaxStyle}
          />
          <McpTrustModal queue={[trustReq]} selectedChoice={0} />
          <StatusBar
            connState="connected"
            varsCount={2}
            bgRunningCount={0}
            skillsCount={1}
            skillsTotal={2}
            mcpReady={1}
            mcpEnabled={2}
            mcpFailed={1}
            mode="ask"
            ctxPercent={20}
            width={110}
          />
        </box>
      )
    }

    const setup = await testRender(<Harness />, { width: 110, height: 42 })
    try {
      await setup.renderOnce()
      const frame = setup.captureCharFrame()
      expect(frame).toContain("✦ 1/2 skills")
      expect(frame).toContain("⚡ 1/2 MCP")
      expect(frame).toContain("8KB")
      expect(frame).toContain("[manual@project]")
      expect(frame).toContain("uvx mcp-server-sqlite")
      expect(frame).toContain("[ro]")
      expect(frame).toContain("read_query")
      expect(frame).toContain("MCP call")
      expect(frame).toContain("sqlite.write_row")
      expect(frame).toContain("不构成用户授权")
      expect(frame).toContain("Project MCP Server Approval")
      expect(frame).toContain("proj_db")
      expect(frame).toContain("bun run server.ts --port 3000")
    } finally {
      setup.renderer.destroy()
    }
  })
})
