/** @jsxImportSource @opentui/react */
import { createCliRenderer, type TextareaRenderable } from "@opentui/core"
import {
  createRoot,
  useKeyboard,
  usePaste,
  useRenderer,
  useTerminalDimensions,
} from "@opentui/react"
import { useEffect, useMemo, useRef, useState } from "react"
import { DaemonClient, type ConnectionState } from "./client/daemon-client"
import type {
  BackgroundTaskInfo,
  ConfigSnapshot,
  DaemonEnvelope,
  PendingApproval,
  PermissionMode,
  PyVarInfo,
  RefineProposal,
  RlmNode,
  SessionInfo,
  TimelineEntry,
} from "./client/protocol"
import { BackgroundTasksPanel } from "./components/BackgroundTasksPanel"
import { ConfigModal } from "./components/ConfigModal"
import { DiffApprovalModal } from "./components/DiffApprovalModal"
import { HelpOverlay } from "./components/HelpOverlay"
import { type PaletteOption, PromptBox } from "./components/PromptBox"
import { RefineModal } from "./components/RefineModal"
import { SessionsModal } from "./components/SessionsModal"
import { StatusBar } from "./components/StatusBar"
import { SubagentPanel } from "./components/SubagentPanel"
import { createTuiSyntaxStyle, TUI_COLORS } from "./components/theme"
import { Timeline } from "./components/Timeline"
import { VarsDrawer } from "./components/VarsDrawer"

export const SLASH_COMMANDS: PaletteOption[] = [
  { cmd: "/config", desc: "Configure OpenAI Base URL, API Key & Model in TUI" },
  { cmd: "/vars", desc: "Toggle Python 3.12 persistent namespace inspector" },
  { cmd: "/tasks", desc: "Toggle Background Tasks & Subagents panel (Ctrl+B)" },
  { cmd: "/sessions", desc: "List zig-agentd sessions (attach / create)" },
  { cmd: "/refine", desc: "Propose Continual Harness Skills / Memory diffs" },
  { cmd: "/compact", desc: "Compact earlier conversation (preserves Python vars)" },
  { cmd: "/clear", desc: "Clear current session conversation history (preserves Python vars)" },
  { cmd: "/rlm", desc: "Open RLM Subagent tree & drill-down view" },
  { cmd: "/reset", desc: "Create and attach a fresh session" },
  { cmd: "/detach", desc: "Detach TUI (keeps zig-agentd & Python kernel alive)" },
]

const MODELS = ["gpt-5.2-codex", "claude-sonnet-4", "o3-mini"] as const
const SPINNER = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

export function App() {
  const renderer = useRenderer()
  const { width } = useTerminalDimensions()
  const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])

  const textareaRef = useRef<TextareaRenderable | null>(null)
  const clientRef = useRef<DaemonClient | null>(null)

  const [connState, setConnState] = useState<ConnectionState>("connecting")
  const [sessionId, setSessionId] = useState("sess-default")
  const [mode, setMode] = useState<PermissionMode>("ask")
  const [modelName, setModelName] = useState<string>(MODELS[0])
  const [skillsCount, setSkillsCount] = useState(0)
  const [streaming, setStreaming] = useState(false)
  const [spinnerIdx, setSpinnerIdx] = useState(0)

  const [entries, setEntries] = useState<TimelineEntry[]>([])
  const [vars, setVars] = useState<PyVarInfo[]>([])
  const [sessions, setSessions] = useState<SessionInfo[]>([])
  const [rlmNodes, setRlmNodes] = useState<RlmNode[]>([])
  const [bgTasks, setBgTasks] = useState<BackgroundTaskInfo[]>([])
  const [bgToast, setBgToast] = useState<string | null>(null)
  const [approvals, setApprovals] = useState<PendingApproval[]>([])
  const [proposals, setProposals] = useState<RefineProposal[]>([])

  const [collapsedPtc, setCollapsedPtc] = useState(false)
  const [thinkingExpanded, setThinkingExpanded] = useState(false)
  const [showVars, setShowVars] = useState(false)
  const [showBgPanel, setShowBgPanel] = useState(false)
  const [showSessions, setShowSessions] = useState(false)
  const [showRlm, setShowRlm] = useState(false)
  const [selectedRlmId, setSelectedRlmId] = useState<string | null>(null)
  const [showRefine, setShowRefine] = useState(false)
  const [showConfig, setShowConfig] = useState(false)
  const [showHelp, setShowHelp] = useState(false)

  const [configSnap, setConfigSnap] = useState<ConfigSnapshot>({
    base_url: "https://api.openai.com/v1",
    model: MODELS[0],
    has_api_key: false,
    api_key_masked: "",
  })
  const [cfgField, setCfgField] = useState<0 | 1 | 2>(1)
  const [cfgBaseUrl, setCfgBaseUrl] = useState("")
  const [cfgApiKey, setCfgApiKey] = useState("")
  const [cfgModel, setCfgModel] = useState("")

  const [diffView, setDiffView] = useState<"unified" | "split">("unified")
  const [rejectMode, setRejectMode] = useState(false)
  const [rejectReason, setRejectReason] = useState("")

  const [pasteChips, setPasteChips] = useState<Array<{ id: number; lines: number; bytes: number; text: string }>>([])
  const [paletteMode, setPaletteMode] = useState<"slash" | "file" | null>(null)
  const [paletteQuery, setPaletteQuery] = useState("")
  const [paletteIndex, setPaletteIndex] = useState(0)

  useEffect(() => {
    if (!streaming) return
    const timer = setInterval(() => {
      setSpinnerIdx((prev) => (prev + 1) % SPINNER.length)
    }, 90)
    return () => clearInterval(timer)
  }, [streaming])

  function handleDaemonEvent(ev: DaemonEnvelope) {
    const p = ev.payload ?? {}
    switch (ev.type) {
      case "session.snapshot": {
        if (typeof p.session_id === "string") setSessionId(p.session_id)
        if (typeof p.mode === "string") setMode(p.mode as PermissionMode)
        if (typeof p.model === "string") setModelName(p.model)
        if (typeof p.skills_count === "number") setSkillsCount(p.skills_count)
        break
      }
      case "user.message": {
        if (typeof p.text === "string") {
          setEntries((prev) => [...prev, { id: `u-${ev.seq}-${Date.now()}`, kind: "user", text: p.text }])
        }
        break
      }
      case "llm.reasoning_delta": {
        const delta = String(p.delta ?? "")
        if (!delta) break
        setEntries((prev) => {
          const last = prev[prev.length - 1]
          if (last?.kind === "thinking") {
            return [...prev.slice(0, -1), { ...last, text: last.text + delta }]
          }
          return [...prev, { id: `th-${ev.seq}-${Date.now()}`, kind: "thinking", text: delta }]
        })
        break
      }
      case "llm.text_delta": {
        const delta = String(p.delta ?? "")
        if (!delta) break
        setEntries((prev) => {
          const last = prev[prev.length - 1]
          if (last?.kind === "assistant") {
            return [...prev.slice(0, -1), { ...last, text: last.text + delta }]
          }
          return [...prev, { id: `as-${ev.seq}-${Date.now()}`, kind: "assistant", text: delta }]
        })
        break
      }
      case "llm.text_done": {
        const txt = String(p.text ?? "")
        if (!txt) break
        setEntries((prev) => {
          const last = prev[prev.length - 1]
          if (last?.kind === "assistant") {
            return [...prev.slice(0, -1), { ...last, text: txt }]
          }
          return [...prev, { id: `as-${ev.seq}-${Date.now()}`, kind: "assistant", text: txt }]
        })
        break
      }
      case "ptc.exec_start": {
        const execId = String(p.id ?? `exec-${ev.seq}`)
        const code = String(p.code ?? "")
        setEntries((prev) => [
          ...prev,
          {
            id: `ptc-${execId}`,
            kind: "ptc",
            execId,
            code,
            stdout: "",
            error: "",
            truncated: false,
            durationMs: 0,
            ok: null,
          },
        ])
        break
      }
      case "ptc.stdout_delta": {
        const execId = String(p.id ?? "")
        const chunk = String(p.chunk ?? "")
        setEntries((prev) =>
          prev.map((e) =>
            e.kind === "ptc" && e.execId === execId
              ? { ...e, stdout: e.stdout + chunk }
              : e,
          ),
        )
        break
      }
      case "ptc.exec_end": {
        const execId = String(p.id ?? "")
        const ok = Boolean(p.ok)
        const durationMs = Number(p.duration_ms ?? 0)
        const truncated = Boolean(p.truncated)
        const error = String(p.error ?? "")
        if (Array.isArray(p.vars)) setVars(p.vars as PyVarInfo[])
        setEntries((prev) =>
          prev.map((e) =>
            e.kind === "ptc" && e.execId === execId
              ? { ...e, ok, durationMs, truncated, error }
              : e,
          ),
        )
        break
      }
      case "approval.request": {
        const item: PendingApproval = {
          call_id: String(p.call_id ?? ""),
          kind: String(p.kind ?? "edit.replace"),
          path: String(p.path ?? ""),
          diff: String(p.diff ?? ""),
          command: String(p.command ?? ""),
        }
        setApprovals((prev) => [...prev, item])
        break
      }
      case "approval.resolved": {
        const callId = String(p.call_id ?? "")
        setApprovals((prev) => prev.filter((a) => a.call_id !== callId))
        if (p.decision === "always") setMode("auto_edit")
        break
      }
      case "vars.snapshot": {
        if (Array.isArray(p.vars)) setVars(p.vars as PyVarInfo[])
        break
      }
      case "session.list_result": {
        if (Array.isArray(p.sessions)) setSessions(p.sessions as SessionInfo[])
        break
      }
      case "rlm.tree_update": {
        if (Array.isArray(p.nodes)) {
          setRlmNodes(
            p.nodes.map((n: any) => ({
              id: String(n.id),
              name: String(n.name),
              task: String(n.task),
              status: (n.status ?? "done") as RlmNode["status"],
              duration: String(n.duration ?? "0.1s"),
              tokens: String(n.tokens ?? "0.4k"),
              logs: [],
            })),
          )
        }
        break
      }
      case "rlm.child_event": {
        const worker = String(p.worker ?? "")
        const line = String(p.line ?? "")
        setRlmNodes((prev) =>
          prev.map((n) => (n.name === worker ? { ...n, logs: [...n.logs, line] } : n)),
        )
        break
      }
      case "bg.task_update": {
        if (Array.isArray(p.tasks)) setBgTasks(p.tasks as BackgroundTaskInfo[])
        break
      }
      case "bg.task_done": {
        const name = String(p.name ?? p.id ?? "task")
        const summary = String(p.summary ?? "completed")
        setBgToast(`Background task [${name}] finished: ${summary}`)
        break
      }
      case "harness.refine_proposal": {
        if (Array.isArray(p.proposals)) {
          setProposals(p.proposals as RefineProposal[])
          setShowRefine(true)
        }
        break
      }
      case "harness.skills_update": {
        if (typeof p.skills_count === "number") setSkillsCount(p.skills_count)
        break
      }
      case "config.snapshot": {
        const snap: ConfigSnapshot = {
          base_url: String(p.base_url ?? "https://api.openai.com/v1"),
          model: String(p.model ?? MODELS[0]),
          has_api_key: Boolean(p.has_api_key),
          api_key_masked: String(p.api_key_masked ?? ""),
        }
        setConfigSnap(snap)
        setModelName(snap.model)
        break
      }
      case "compact.summary": {
        setEntries((prev) => [
          {
            id: `cmp-${ev.seq}-${Date.now()}`,
            kind: "compact",
            summary: String(p.summary ?? "Session compacted."),
          },
        ])
        break
      }
      case "session.cleared": {
        setEntries([])
        setPasteChips([])
        setRlmNodes([])
        setSelectedRlmId(null)
        setBgToast(null)
        break
      }
      case "mode.changed": {
        if (typeof p.mode === "string") setMode(p.mode as PermissionMode)
        break
      }
      case "daemon.status": {
        setStreaming(p.state === "running")
        break
      }
      case "error": {
        setEntries((prev) => [
          ...prev,
          { id: `err-${ev.seq}-${Date.now()}`, kind: "system", text: String(p.message ?? "Error"), tone: "error" },
        ])
        break
      }
    }
  }

  useEffect(() => {
    const client = new DaemonClient({
      onEvent: handleDaemonEvent,
      onStateChange: (next) => {
        setConnState(next)
        if (next === "connected") {
          client.attachSession("latest")
          client.requestVars()
          client.listBgTasks()
          client.getConfig()
        }
      },
    })
    clientRef.current = client
    void client.connect().catch((err) => {
      setEntries((prev) => [
        ...prev,
        {
          id: `conn-err-${Date.now()}`,
          kind: "system",
          text: `Failed to attach daemon: ${err instanceof Error ? err.message : String(err)}`,
          tone: "error",
        },
      ])
    })
    return () => {
      client.close()
    }
  }, [])

  const promptFocused = !showSessions && !showRefine && !showRlm && !showConfig && !rejectMode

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
      setEntries((prev) => [
        ...prev,
        {
          id: `paste-${Date.now()}`,
          kind: "system",
          text: `Collapsed pasted snippet (${lineCount} lines) into prompt attachment.`,
          tone: "info",
        },
      ])
    }
  })

  function runSlashCommand(cmd: string) {
    const client = clientRef.current
    if (cmd === "/config") {
      client?.getConfig()
      setCfgBaseUrl(configSnap.base_url)
      setCfgApiKey("")
      setCfgModel(configSnap.model)
      setCfgField(1)
      setShowConfig(true)
      return
    }
    if (cmd === "/vars") {
      setShowVars((v) => !v)
      client?.requestVars()
      return
    }
    if (cmd === "/tasks") {
      setShowBgPanel((v) => !v)
      client?.listBgTasks()
      return
    }
    if (cmd === "/sessions") {
      setShowSessions((v) => !v)
      client?.listSessions()
      return
    }
    if (cmd === "/refine") {
      client?.runRefine()
      return
    }
    if (cmd === "/compact") {
      client?.runCompact()
      return
    }
    if (cmd === "/clear") {
      setEntries([])
      setPasteChips([])
      setRlmNodes([])
      setSelectedRlmId(null)
      setBgToast(null)
      if (client?.getConnectionState() === "connected") {
        client.clearSession()
      }
      return
    }
    if (cmd === "/rlm") {
      setShowRlm((v) => !v)
      return
    }
    if (cmd === "/reset") {
      setEntries([])
      client?.createSession("New PTC Session")
      return
    }
    if (cmd === "/detach") {
      client?.close()
      renderer.destroy()
    }
  }

  function handlePromptContentChange(val: string) {
    if (!val.includes("\n") && !/\s/.test(val) && val.startsWith("/")) {
      setPaletteMode("slash")
      setPaletteQuery(val.trim())
      setPaletteIndex(0)
    } else if (/@\S*$/.test(val)) {
      setPaletteMode("file")
      setPaletteQuery(val.match(/@\S*$/)?.[0] ?? "@")
      setPaletteIndex(0)
    } else if (paletteMode !== null) {
      setPaletteMode(null)
    }
  }

  function submitText(raw: string) {
    const text = raw.trim()
    textareaRef.current?.clear()
    setPaletteMode(null)

    if (!text && pasteChips.length === 0) return

    if (text.startsWith("/") && SLASH_COMMANDS.some((c) => c.cmd === text)) {
      runSlashCommand(text)
      return
    }

    const pastedPrefix = pasteChips.map((p) => p.text).join("\n\n")
    const combined = [pastedPrefix, text].filter(Boolean).join("\n\n")
    setPasteChips([])
    clientRef.current?.submitPrompt(combined)
  }

  useKeyboard((key) => {
    const activeApproval = approvals[0]

    // 0. ConfigModal navigation (Tab / Shift+Tab / Up / Down / Esc)
    if (showConfig) {
      if (key.name === "escape") {
        key.preventDefault()
        setShowConfig(false)
        return
      }
      if ((key.name === "tab" && key.shift) || key.name === "up") {
        key.preventDefault()
        setCfgField((f) => ((f + 2) % 3) as 0 | 1 | 2)
        return
      }
      if ((key.name === "tab" && !key.shift) || key.name === "down") {
        key.preventDefault()
        setCfgField((f) => ((f + 1) % 3) as 0 | 1 | 2)
        return
      }
      return
    }

    // 1. Handle inline reject feedback typing
    if (rejectMode && activeApproval) {
      if (key.name === "escape") {
        setRejectMode(false)
        setRejectReason("")
        return
      }
      if (key.name === "return" || key.name === "enter") {
        clientRef.current?.resolveApproval(
          activeApproval.call_id,
          "reject",
          rejectReason || "Rejected by user",
        )
        setRejectMode(false)
        setRejectReason("")
        return
      }
      if (key.name === "backspace") {
        setRejectReason((r) => r.slice(0, -1))
        return
      }
      if (key.sequence && key.sequence.length === 1 && !key.ctrl && !key.meta) {
        setRejectReason((r) => r + key.sequence)
      }
      return
    }

    // 2. Global Ctrl shortcuts
    if (key.ctrl && key.name === "o") {
      setCollapsedPtc((v) => !v)
      return
    }
    if (key.ctrl && key.name === "t") {
      setThinkingExpanded((v) => !v)
      return
    }
    if (key.ctrl && key.name === "b") {
      setShowBgPanel((v) => !v)
      clientRef.current?.listBgTasks()
      return
    }

    // 3. Shift+Tab permission mode cycle
    if (key.shift && key.name === "tab") {
      const next: PermissionMode =
        mode === "ask" ? "auto_edit" : mode === "auto_edit" ? "plan" : "ask"
      setMode(next)
      clientRef.current?.setMode(next)
      return
    }

    // 4. Escape closes overlays / interrupts stream
    if (key.name === "escape") {
      if (streaming) {
        clientRef.current?.interruptStream()
        return
      }
      if (showHelp) return setShowHelp(false)
      if (selectedRlmId) return setSelectedRlmId(null)
      if (showRlm) return setShowRlm(false)
      if (showSessions) return setShowSessions(false)
      if (showRefine) return setShowRefine(false)
      if (showBgPanel) return setShowBgPanel(false)
      if (showVars) return setShowVars(false)
      if (bgToast) return setBgToast(null)
      if (paletteMode) return setPaletteMode(null)
      return
    }

    // 5. Approval modal hotkeys
    if (activeApproval) {
      if (activeApproval.kind === "sh.run") {
        if (key.name === "r") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "allow")
          return
        }
        if (key.name === "x") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "reject", "Skipped shell command")
          return
        }
      } else {
        if (key.name === "y") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "allow")
          return
        }
        if (key.name === "a") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "always")
          return
        }
        if (key.name === "n") {
          setRejectMode(true)
          setRejectReason("")
          return
        }
        if (key.name === "v") {
          setDiffView((v) => (v === "unified" ? "split" : "unified"))
          return
        }
      }
    }

    // 6. Refine modal hotkeys
    if (showRefine && proposals[0]) {
      if (key.name === "y") {
        const p = proposals[0]
        clientRef.current?.applyRefine(p.target, p.new_content)
        setProposals((prev) => prev.slice(1))
        if (proposals.length <= 1) setShowRefine(false)
        return
      }
    }

    // 7. Create session shortcut inside /sessions
    if (showSessions && key.name === "c") {
      clientRef.current?.createSession("New PTC Session")
      setShowSessions(false)
      return
    }

    // 8. Handle palette navigation & `?` shortcut
    const curVal = textareaRef.current?.plainText ?? ""
    if (paletteMode && (key.name === "up" || key.name === "down")) {
      key.preventDefault()
      const len = paletteOptions.length
      if (len > 0) {
        setPaletteIndex((idx) => (key.name === "down" ? (idx + 1) % len : (idx - 1 + len) % len))
      }
      return
    }
    if (paletteMode && key.name === "tab") {
      key.preventDefault()
      const selected = paletteOptions[paletteIndex]
      if (selected) {
        if (paletteMode === "slash") {
          textareaRef.current?.clear()
          setPaletteMode(null)
          runSlashCommand(selected.cmd)
        } else {
          const nextText = curVal.replace(/@\S*$/, selected.cmd + " ")
          textareaRef.current?.setText(nextText)
          setPaletteMode(null)
        }
      }
      return
    }

    if (promptFocused && key.sequence === "?" && curVal.length === 0) {
      key.preventDefault()
      setShowHelp((v) => !v)
    }
  })

  const paletteOptions: PaletteOption[] =
    paletteMode === "slash"
      ? SLASH_COMMANDS.filter((c) => c.cmd.startsWith(paletteQuery))
      : paletteMode === "file"
        ? [
            { cmd: "@zig/responses.zig", desc: "SSE event collector" },
            { cmd: "@zig/daemon/server.zig", desc: "Unix socket daemon" },
            { cmd: "@python/ptc_worker/runtime.py", desc: "Persistent Python REPL" },
            { cmd: "@docs/DESIGN.md", desc: "Core design specification" },
          ].filter((f) => f.cmd.startsWith(paletteQuery))
        : []

  const bgRunningCount = bgTasks.filter((t) => t.status === "running").length
  const ctxPercent = Math.min(98, Math.max(4, entries.length * 4))

  async function saveConfigFromModal() {
    const client = clientRef.current
    if (!client) {
      setEntries((prev) => [
        ...prev,
        {
          id: `cfg-err-${Date.now()}`,
          kind: "system",
          text: "Daemon is not connected; cannot save /config.",
          tone: "error",
        },
      ])
      return
    }

    const ackPromise = client.waitForEvent((ev) => ev.type === "config.snapshot", 3000)
    client.setConfig({
      base_url: cfgBaseUrl.trim() || undefined,
      api_key: cfgApiKey.trim() || undefined,
      model: cfgModel.trim() || undefined,
    })
    setShowConfig(false)
    setCfgApiKey("")

    try {
      const ev = await ackPromise
      const p = ev.payload ?? {}
      setEntries((prev) => [
        ...prev,
        {
          id: `cfg-${Date.now()}`,
          kind: "system",
          text: `Saved API config (~/.zig-agent/config.json): model=${String(p.model ?? modelName)} · base_url=${String(p.base_url ?? configSnap.base_url)} · api_key=${p.has_api_key ? String(p.api_key_masked ?? "set") : "NOT SET"}`,
          tone: p.has_api_key ? "success" : "warn",
        },
      ])
    } catch {
      setEntries((prev) => [
        ...prev,
        {
          id: `cfg-err-${Date.now()}`,
          kind: "system",
          text: "Failed to confirm /config with zig-agentd (daemon may be stale or disconnected). Restart zig-agentd and retry.",
          tone: "error",
        },
      ])
    }
  }

  return (
    <box flexDirection="column" height="100%">
      {/* Single-row terminal header */}
      <box
        flexDirection="row"
        justifyContent="space-between"
        paddingLeft={1}
        paddingRight={1}
        height={1}
        flexShrink={0}
      >
        <text fg={TUI_COLORS.accent}>
          {`◆ zig-agent v0.1.0 · [${modelName}] · ${process.cwd()}`}
        </text>
        <text fg={connState === "connected" ? TUI_COLORS.green : TUI_COLORS.amber}>
          {connState === "connected"
            ? "● daemon:agentd.sock"
            : connState === "reconnecting"
              ? "⟳ reconnecting agentd.sock..."
              : "○ disconnected"}
        </text>
      </box>

      {/* Main Content Area + Optional /vars Split */}
      <box flexDirection="row" flexGrow={1} flexBasis={0} minHeight={0}>
        <box flexDirection="column" flexGrow={1} flexBasis={0} minHeight={0} minWidth={0}>
          {showRlm ? (
            <SubagentPanel
              nodes={rlmNodes}
              bgTasks={bgTasks}
              selectedId={selectedRlmId}
              onSelect={setSelectedRlmId}
              onKillBg={(id) => clientRef.current?.killBgTask(id)}
              onClose={() => setShowRlm(false)}
            />
          ) : (
            <Timeline
              entries={entries}
              collapsedPtc={collapsedPtc}
              thinkingExpanded={thinkingExpanded}
              syntaxStyle={syntaxStyle}
            />
          )}
        </box>

        {!showVars || width >= 100 ? (
          <VarsDrawer visible={showVars} vars={vars} compact={false} />
        ) : null}
      </box>

      {showVars && width < 100 ? <VarsDrawer visible={showVars} vars={vars} compact /> : null}

      <SessionsModal
        visible={showSessions}
        sessions={sessions}
        onAttach={(sid) => {
          setEntries([])
          clientRef.current?.attachSession(sid)
          setShowSessions(false)
        }}
        onCreateNew={() => {
          clientRef.current?.createSession("New PTC Session")
          setShowSessions(false)
        }}
      />

      <RefineModal
        visible={showRefine}
        proposals={proposals}
        syntaxStyle={syntaxStyle}
        onApply={(p) => clientRef.current?.applyRefine(p.target, p.new_content)}
      />

      <ConfigModal
        visible={showConfig}
        config={configSnap}
        activeField={cfgField}
        baseUrlInput={cfgBaseUrl}
        apiKeyInput={cfgApiKey}
        modelInput={cfgModel}
        onChangeBaseUrl={setCfgBaseUrl}
        onChangeApiKey={setCfgApiKey}
        onChangeModel={setCfgModel}
        onSave={saveConfigFromModal}
      />

      <DiffApprovalModal
        queue={approvals}
        diffView={diffView}
        rejectMode={rejectMode}
        rejectReason={rejectReason}
        syntaxStyle={syntaxStyle}
      />

      <BackgroundTasksPanel
        visible={showBgPanel}
        tasks={bgTasks}
        toast={bgToast}
        onKill={(id) => clientRef.current?.killBgTask(id)}
      />

      <HelpOverlay visible={showHelp} />

      <PromptBox
        textareaRef={textareaRef}
        focused={promptFocused}
        streaming={streaming}
        spinnerChar={SPINNER[spinnerIdx] ?? "⠋"}
        pasteChips={pasteChips}
        paletteMode={paletteMode}
        paletteOptions={paletteOptions}
        paletteIndex={paletteIndex}
        onContentChange={handlePromptContentChange}
        onSubmitText={submitText}
        onSelectPalette={(cmd) => {
          if (paletteMode === "slash") {
            textareaRef.current?.clear()
            setPaletteMode(null)
            runSlashCommand(cmd)
          } else {
            const cur = textareaRef.current?.plainText ?? ""
            const nextText = cur.replace(/@\S*$/, cmd + " ")
            textareaRef.current?.setText(nextText)
            setPaletteMode(null)
          }
        }}
      />

      <StatusBar
        sessionId={sessionId}
        varsCount={vars.length}
        bgRunningCount={bgRunningCount}
        skillsCount={skillsCount}
        mode={mode}
        ctxPercent={ctxPercent}
      />
    </box>
  )
}

if (import.meta.main) {
  const renderer = await createCliRenderer({ exitOnCtrlC: true })
  createRoot(renderer).render(<App />)
}
