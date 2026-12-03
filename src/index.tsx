/** @jsxImportSource @opentui/react */
import { createCliRenderer, type TextareaRenderable } from "@opentui/core"
import {
  createRoot,
  useKeyboard,
  usePaste,
  useRenderer,
  useTerminalDimensions,
} from "@opentui/react"
import { basename } from "node:path"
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
  RestoreResult,
  SandboxBackend,
  SessionInfo,
  TurnInfo,
  TimelineEntry,
} from "./client/protocol"
import { nextPermissionMode } from "./client/protocol"
import { BackgroundTasksPanel } from "./components/BackgroundTasksPanel"
import { ConfigModal } from "./components/ConfigModal"
import {
  DiffApprovalModal,
  getApprovalOptionCount,
  isCellApproval,
  isReadApproval,
  isShellApproval,
} from "./components/DiffApprovalModal"
import { HelpOverlay } from "./components/HelpOverlay"
import { type PaletteOption, PromptBox } from "./components/PromptBox"
import { RefineModal } from "./components/RefineModal"
import { RewindModal } from "./components/RewindModal"
import { SessionsModal } from "./components/SessionsModal"
import { StatusBar } from "./components/StatusBar"
import { SubagentPanel } from "./components/SubagentPanel"
import { createTuiSyntaxStyle, TUI_COLORS } from "./components/theme"
import { type PtcViewMode, Timeline } from "./components/Timeline"
import { VarsDrawer } from "./components/VarsDrawer"

export const SLASH_COMMANDS: PaletteOption[] = [
  { cmd: "/config", desc: "Configure OpenAI Base URL, API Key & Model in TUI" },
  { cmd: "/vars", desc: "Toggle Python 3.12 persistent namespace inspector" },
  { cmd: "/tasks", desc: "Toggle Background Tasks & Subagents panel (Ctrl+B)" },
  { cmd: "/sessions", desc: "List pylond sessions (attach / create)" },
  { cmd: "/refine", desc: "Propose Continual Harness Skills / Memory diffs" },
  { cmd: "/compact", desc: "Compact earlier conversation (preserves Python vars)" },
  { cmd: "/undo", desc: "Undo the last turn: conversation, Python vars and workspace files" },
  { cmd: "/redo", desc: "Redo what the last /undo took back" },
  { cmd: "/rewind", desc: "Pick a turn and go back to before it" },
  { cmd: "/clear", desc: "Start a fresh session (the current one is kept in /sessions)" },
  { cmd: "/rlm", desc: "Open RLM Subagent tree & drill-down view" },
  { cmd: "/reset", desc: "Alias of /clear" },
  { cmd: "/detach", desc: "Detach TUI (keeps pylond & Python kernel alive)" },
]

const MODELS = ["gpt-5.2-codex", "claude-sonnet-4", "o3-mini"] as const
const SPINNER = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

export function App() {
  const renderer = useRenderer()
  const { width } = useTerminalDimensions()
  const syntaxStyle = useMemo(() => createTuiSyntaxStyle(renderer.nativeScene), [renderer])

  const textareaRef = useRef<TextareaRenderable | null>(null)
  const clientRef = useRef<DaemonClient | null>(null)
  // Session to re-attach to after a reconnect (null until the first attach).
  const attachedRef = useRef<string | null>(null)

  const [connState, setConnState] = useState<ConnectionState>("connecting")
  const [workspace, setWorkspace] = useState(process.cwd())
  const [sessionId, setSessionId] = useState("sess-default")
  const [mode, setMode] = useState<PermissionMode>("ask")
  const [sandbox, setSandbox] = useState<SandboxBackend | null>(null)
  const [modelName, setModelName] = useState<string>(MODELS[0])
  const [skillsCount, setSkillsCount] = useState(0)
  const [ctxPercent, setCtxPercent] = useState(0)
  const [streaming, setStreaming] = useState(false)
  const [spinnerIdx, setSpinnerIdx] = useState(0)

  const [entries, setEntries] = useState<TimelineEntry[]>([])
  const [vars, setVars] = useState<PyVarInfo[]>([])
  const [sessions, setSessions] = useState<SessionInfo[]>([])
  const [turns, setTurns] = useState<TurnInfo[]>([])
  const [rewindRestoreFiles, setRewindRestoreFiles] = useState(true)
  const [rlmNodes, setRlmNodes] = useState<RlmNode[]>([])
  const [bgTasks, setBgTasks] = useState<BackgroundTaskInfo[]>([])
  const [bgToast, setBgToast] = useState<string | null>(null)
  const [approvals, setApprovals] = useState<PendingApproval[]>([])
  const [proposals, setProposals] = useState<RefineProposal[]>([])

  const [ptcViewMode, setPtcViewMode] = useState<PtcViewMode>("steps")
  const [thinkingExpanded, setThinkingExpanded] = useState(false)
  const [showVars, setShowVars] = useState(false)
  const [showBgPanel, setShowBgPanel] = useState(false)
  const [showSessions, setShowSessions] = useState(false)
  const [showRewind, setShowRewind] = useState(false)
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
  const [cellExpanded, setCellExpanded] = useState(false)
  const [approvalChoice, setApprovalChoice] = useState<0 | 1 | 2>(0)
  const [rejectMode, setRejectMode] = useState(false)
  const [rejectReason, setRejectReason] = useState("")

  const [pasteChips, setPasteChips] = useState<Array<{ id: number; lines: number; bytes: number; text: string }>>([])
  const pendingDraft = useRef<{ text: string; chips: typeof pasteChips; shell: boolean } | null>(null)
  const [shellMode, setShellMode] = useState(false)
  const [paletteMode, setPaletteMode] = useState<"slash" | "file" | null>(null)
  const [paletteQuery, setPaletteQuery] = useState("")
  const [paletteIndex, setPaletteIndex] = useState(0)

  useEffect(() => {
    setCellExpanded(false)
  }, [approvals[0]?.call_id])

  useEffect(() => {
    if (!streaming) return
    const timer = setInterval(() => {
      setSpinnerIdx((prev) => (prev + 1) % SPINNER.length)
    }, 90)
    return () => clearInterval(timer)
  }, [streaming])

  function updateCtx(p: Record<string, any>) {
    const used = Number(p.history_bytes)
    const limit = Number(p.compact_threshold)
    if (Number.isFinite(used) && limit > 0) setCtxPercent(Math.min(100, Math.round((used / limit) * 100)))
  }

  function handleDaemonEvent(ev: DaemonEnvelope) {
    const p = ev.payload ?? {}
    switch (ev.type) {
      case "session.attached": {
        // A (re)attach replays the whole session: start from a clean slate.
        if (typeof p.session_id === "string") {
          attachedRef.current = p.session_id
          setSessionId(p.session_id)
        }
        pendingDraft.current = null
        setEntries([])
        setVars([])
        setApprovals([])
        setRlmNodes([])
        setSelectedRlmId(null)
        break
      }
      case "session.snapshot": {
        if (typeof p.session_id === "string") setSessionId(p.session_id)
        if (typeof p.workspace === "string") setWorkspace(p.workspace)
        if (typeof p.mode === "string") setMode(p.mode as PermissionMode)
        if (typeof p.sandbox === "string") setSandbox(p.sandbox as SandboxBackend)
        if (typeof p.model === "string") setModelName(p.model)
        if (typeof p.skills_count === "number") setSkillsCount(p.skills_count)
        if (typeof p.busy === "boolean") setStreaming(p.busy)
        if (p.kernel_alive === true) clientRef.current?.requestVars()
        updateCtx(p)
        break
      }
      case "llm.usage": {
        updateCtx(p)
        break
      }
      case "llm.reasoning_done": {
        // Deltas are not persisted; on replay this is the only reasoning event.
        const txt = String(p.text ?? "")
        if (!txt) break
        setEntries((prev) => {
          const last = prev[prev.length - 1]
          if (last?.kind === "thinking") return [...prev.slice(0, -1), { ...last, text: txt }]
          return [...prev, { id: `th-${ev.seq}-${Date.now()}`, kind: "thinking", text: txt }]
        })
        break
      }
      case "system.notice": {
        const text = String(p.text ?? "")
        if (text) setEntries((prev) => [...prev, { id: `ntc-${ev.seq}-${Date.now()}`, kind: "system", text, tone: "info" }])
        break
      }
      case "ptc.kernel_started": {
        if (p.revived) {
          const restored = Array.isArray(p.restored) ? p.restored.join(", ") : ""
          const skipped = Array.isArray(p.skipped) ? p.skipped.join(", ") : ""
          setEntries((prev) => [
            ...prev,
            {
              id: `kern-${ev.seq}-${Date.now()}`,
              kind: "system",
              text: `Python kernel restored from its snapshot — restored: ${restored || "nothing"}${skipped ? ` · not restored: ${skipped}` : ""}`,
              tone: skipped ? "warn" : "info",
            },
          ])
        } else if (p.restarted) {
          setEntries((prev) => [
            ...prev,
            {
              id: `kern-${ev.seq}-${Date.now()}`,
              kind: "system",
              text: "Python kernel restarted with no snapshot — earlier variables are gone.",
              tone: "warn",
            },
          ])
        }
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
        const finalOut = String(p.stdout ?? "") + String(p.stderr ?? "") + String(p.subprocess_output ?? "")
        if (Array.isArray(p.vars)) setVars(p.vars as PyVarInfo[])
        setEntries((prev) => {
          const idx = prev.findIndex((e) => e.kind === "ptc" && e.execId === execId)
          if (idx >= 0) {
            return prev.map((e, i) =>
              i === idx && e.kind === "ptc"
                ? { ...e, ok, durationMs, truncated, error, stdout: e.stdout || finalOut }
                : e,
            )
          }
          return [
            ...prev,
            {
              id: `ptc-${execId || ev.seq}-${Date.now()}`,
              kind: "ptc",
              execId: execId || `exec-${ev.seq}`,
              code: String(p.code ?? ""),
              stdout: finalOut,
              error,
              truncated,
              durationMs,
              ok,
            },
          ]
        })
        break
      }
      case "shell.exec_start": {
        const execId = String(p.id ?? `sh-${ev.seq}`)
        const command = String(p.command ?? "")
        setEntries((prev) => [
          ...prev,
          {
            id: `shell-${execId}`,
            kind: "shell",
            execId,
            command,
            stdout: "",
            stderr: "",
            exitCode: null,
            durationMs: 0,
            timedOut: false,
            cancelled: false,
            truncated: false,
          },
        ])
        break
      }
      case "shell.output_delta": {
        const execId = String(p.id ?? "")
        const stream = p.stream === "stderr" ? "stderr" : "stdout"
        const chunk = String(p.chunk ?? "")
        if (!chunk) break
        setEntries((prev) =>
          prev.map((e) =>
            e.kind === "shell" && e.execId === execId
              ? stream === "stderr"
                ? { ...e, stderr: e.stderr + chunk }
                : { ...e, stdout: e.stdout + chunk }
              : e,
          ),
        )
        break
      }
      case "shell.exec_end": {
        const execId = String(p.id ?? "")
        const command = String(p.command ?? "")
        const exitCode = Number(p.exit_code ?? 0)
        const durationMs = Number(p.duration_ms ?? 0)
        const timedOut = Boolean(p.timed_out)
        const cancelled = Boolean(p.cancelled)
        const truncated = Boolean(p.truncated)
        const stdout = typeof p.stdout === "string" ? p.stdout : undefined
        const stderr = typeof p.stderr === "string" ? p.stderr : undefined
        setEntries((prev) => {
          const idx = prev.findIndex((e) => e.kind === "shell" && e.execId === execId)
          if (idx >= 0) {
            return prev.map((e, i) =>
              i === idx && e.kind === "shell"
                ? {
                    ...e,
                    command: e.command || command,
                    stdout: stdout !== undefined ? stdout : e.stdout,
                    stderr: stderr !== undefined ? stderr : e.stderr,
                    exitCode,
                    durationMs,
                    timedOut,
                    cancelled,
                    truncated,
                  }
                : e,
            )
          }
          return [
            ...prev,
            {
              id: `shell-${execId || ev.seq}-${Date.now()}`,
              kind: "shell",
              execId: execId || `sh-${ev.seq}`,
              command,
              stdout: stdout ?? "",
              stderr: stderr ?? "",
              exitCode,
              durationMs,
              timedOut,
              cancelled,
              truncated,
            },
          ]
        })
        break
      }
      case "approval.request": {
        const item: PendingApproval = {
          call_id: String(p.call_id ?? ""),
          session_id: String(p.session_id ?? ev.session_id ?? ""),
          kind: String(p.kind ?? "edit.replace"),
          path: String(p.path ?? ""),
          diff: String(p.diff ?? ""),
          command: String(p.command ?? ""),
          outside_workspace: Boolean(p.outside_workspace),
          escalate: Boolean(p.escalate),
          review_fallback: Boolean(p.review_fallback),
          justification: String(p.justification ?? ""),
        }
        setApprovals((prev) => (prev.some((a) => a.call_id === item.call_id) ? prev : [...prev, item]))
        break
      }
      case "approval.resolved": {
        const callId = String(p.call_id ?? "")
        setApprovals((prev) => prev.filter((a) => a.call_id !== callId))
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
      case "turn.list_result": {
        if (Array.isArray(p.items)) setTurns(p.items as TurnInfo[])
        break
      }
      case "session.restore_result": {
        const r = p as RestoreResult
        const restored = r.files?.restored?.length ?? 0
        const deleted = r.files?.deleted?.length ?? 0
        const files = r.files?.note ? r.files.note : `${restored} file(s) restored, ${deleted} deleted`
        const kernel = r.kernel?.has_snapshot ? "Python vars come back on the next run" : "Python kernel starts empty"
        setEntries((prev) => [
          ...prev,
          {
            id: `rst-${ev.seq}-${Date.now()}`,
            kind: "system",
            text: `${r.op === "redo" ? "Redo" : "Undo"} done — ${files}; ${kernel}.${r.redo_available ? " /redo is available." : ""}`,
            tone: "success",
          },
        ])
        break
      }
      case "rlm.tree_update": {
        if (Array.isArray(p.nodes)) {
          setRlmNodes((prev) =>
            p.nodes.map((n: any) => ({
              id: String(n.id),
              session_id: String(n.session_id ?? ""),
              name: String(n.name),
              task: String(n.task),
              status: (n.status ?? "running") as RlmNode["status"],
              duration: String(n.duration ?? ""),
              tokens: String(n.tokens ?? ""),
              result: String(n.result ?? ""),
              logs: prev.find((old) => old.id === String(n.id))?.logs ?? [],
            })),
          )
        }
        break
      }
      case "rlm.child_event": {
        const sid = String(p.session_id ?? "")
        const line = String(p.line ?? "")
        setRlmNodes((prev) =>
          prev.map((n) => (n.session_id === sid ? { ...n, logs: [...n.logs.slice(-199), line] } : n)),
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
        if (typeof p.applied === "string") {
          setEntries((prev) => [
            ...prev,
            { id: `ref-${ev.seq}-${Date.now()}`, kind: "system", text: `Applied harness proposal → ${p.applied}`, tone: "success" },
          ])
        }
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
      case "mode.changed": {
        if (typeof p.mode === "string") setMode(p.mode as PermissionMode)
        break
      }
      case "daemon.status": {
        setStreaming(p.state === "running")
        break
      }
      case "turn.accepted": {
        const draft = pendingDraft.current
        pendingDraft.current = null
        if (!draft) break
        if (textareaRef.current?.plainText === draft.text) textareaRef.current.clear()
        if (draft.shell) setShellMode(false)
        else setPasteChips((prev) => prev.filter((p) => !draft.chips.includes(p)))
        break
      }
      case "error": {
        pendingDraft.current = null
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
        if (next !== "connected") pendingDraft.current = null
        if (next === "connected") {
          client.attachSession(attachedRef.current ?? "latest")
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

  const activeApprovalCallId = approvals[0]?.call_id ?? null
  useEffect(() => {
    setApprovalChoice(0)
    setRejectMode(false)
    setRejectReason("")
  }, [activeApprovalCallId])

  const promptFocused =
    approvals.length === 0 && !showBgPanel && !showSessions && !showRewind && !showRefine && !showRlm && !showConfig && !rejectMode

  function focusPromptIfActive() {
    if (!promptFocused) return
    const ta = textareaRef.current
    if (!ta || ta.isDestroyed || ta.focused) return
    ta.focus()
  }

  useEffect(() => {
    const onFocus = () => focusPromptIfActive()
    renderer.on("focus", onFocus)
    return () => {
      renderer.off("focus", onFocus)
    }
  }, [renderer, promptFocused])

  usePaste((event) => {
    if (!promptFocused || shellMode) return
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
    if (cmd === "/clear" || cmd === "/reset") {
      // A fresh session; the current one stays in /sessions with its kernel snapshot.
      setPasteChips([])
      setBgToast(null)
      client?.createSession("New PTC Session")
      return
    }
    if (cmd === "/undo") {
      client?.undo()
      return
    }
    if (cmd === "/redo") {
      client?.redo()
      return
    }
    if (cmd === "/rewind") {
      setTurns([])
      setRewindRestoreFiles(true)
      setShowRewind(true)
      client?.listTurns()
      return
    }
    if (cmd === "/rlm") {
      setShowRlm((v) => !v)
      return
    }
    if (cmd === "/detach") {
      client?.close()
      renderer.destroy()
    }
  }

  function handlePromptContentChange(val: string) {
    if (shellMode) {
      if (paletteMode !== null) setPaletteMode(null)
      return
    }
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
    if (!shellMode && SLASH_COMMANDS.some((c) => c.cmd === text)) {
      textareaRef.current?.clear()
      setPaletteMode(null)
      runSlashCommand(text)
      return
    }
    if (!text && (shellMode || pasteChips.length === 0)) return
    if (streaming || pendingDraft.current || connState !== "connected") return

    pendingDraft.current = { text: raw, chips: pasteChips, shell: shellMode }
    setPaletteMode(null)
    if (shellMode) clientRef.current?.execShell(text)
    else {
      const combined = [...pasteChips.map((p) => p.text), text].filter(Boolean).join("\n\n")
      clientRef.current?.submitPrompt(combined)
    }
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
      setPtcViewMode((m) => (m === "steps" ? "code" : m === "code" ? "summary" : "steps"))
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
      const next = nextPermissionMode(mode)
      setMode(next)
      clientRef.current?.setMode(next)
      return
    }

    // 4. Escape closes overlays / interrupts stream / rejects approval
    if (key.name === "escape") {
      if (activeApproval) {
        key.preventDefault()
        setRejectMode(true)
        setRejectReason("")
        return
      }
      if (showHelp) return setShowHelp(false)
      if (selectedRlmId) return setSelectedRlmId(null)
      if (showRlm) return setShowRlm(false)
      if (showSessions) return setShowSessions(false)
      if (showRewind) return setShowRewind(false)
      if (showRefine) return setShowRefine(false)
      if (showBgPanel) return setShowBgPanel(false)
      if (showVars) return setShowVars(false)
      if (bgToast) return setBgToast(null)
      if (paletteMode) return setPaletteMode(null)
      if (shellMode) {
        key.preventDefault()
        setShellMode(false)
        return
      }
      if (streaming) {
        clientRef.current?.interruptStream()
        return
      }
      return
    }

    // 5. Claude Code-style Approval modal navigation & hotkeys
    if (activeApproval) {
      const optCount = getApprovalOptionCount(activeApproval)
      const isShell = isShellApproval(activeApproval.kind)
      const isRead = isReadApproval(activeApproval)

      const runChoice = (idx: number) => {
        if (idx === 0) {
          clientRef.current?.resolveApproval(activeApproval.call_id, "allow")
          return
        }
        if (optCount === 3 && idx === 1) {
          clientRef.current?.resolveApproval(activeApproval.call_id, "always")
          return
        }
        setRejectMode(true)
        setRejectReason("")
      }

      if (key.name === "up") {
        key.preventDefault()
        setApprovalChoice((c) => ((c - 1 + optCount) % optCount) as 0 | 1 | 2)
        return
      }
      if (key.name === "down") {
        key.preventDefault()
        setApprovalChoice((c) => ((c + 1) % optCount) as 0 | 1 | 2)
        return
      }
      if (key.name === "return" || key.name === "enter") {
        key.preventDefault()
        runChoice(approvalChoice)
        return
      }
      if (key.sequence === "1" || key.sequence === "2" || (key.sequence === "3" && optCount === 3)) {
        key.preventDefault()
        const idx = (Number(key.sequence) - 1) as 0 | 1 | 2
        setApprovalChoice(idx)
        runChoice(idx)
        return
      }

      if (activeApproval.diff.length > 0 && key.name === "v") {
        setDiffView((v) => (v === "unified" ? "split" : "unified"))
        return
      }

      if (isCellApproval(activeApproval.kind) && key.name === "e") {
        setCellExpanded((v) => !v)
        return
      }

      if (isShell) {
        if (key.name === "r") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "allow")
          return
        }
        if (key.name === "a") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "always")
          return
        }
        if (key.name === "x") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "reject", "Skipped shell command")
          return
        }
        if (key.name === "n") {
          setRejectMode(true)
          setRejectReason("")
          return
        }
      } else {
        if (key.name === "y") {
          clientRef.current?.resolveApproval(activeApproval.call_id, "allow")
          return
        }
        if (key.name === "a" && activeApproval.diff.length > 0 && optCount === 3) {
          clientRef.current?.resolveApproval(activeApproval.call_id, "always")
          return
        }
        if (key.name === "n") {
          setRejectMode(true)
          setRejectReason("")
          return
        }
      }
    }

    // 6. Refine modal hotkeys
    if (showRefine && proposals[0]) {
      if (key.name === "y") {
        const p = proposals[0]
        clientRef.current?.applyRefine(p.id)
        setProposals((prev) => prev.slice(1))
        if (proposals.length <= 1) setShowRefine(false)
        return
      }
    }

    // Toggle file restore inside /rewind
    if (showRewind && key.name === "f") {
      setRewindRestoreFiles((v) => !v)
      return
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

    if (promptFocused && !shellMode && !paletteMode && curVal.length === 0 && key.sequence === "!" && !key.ctrl && !key.meta) {
      key.preventDefault()
      setShellMode(true)
      return
    }

    if (promptFocused && shellMode && curVal.length === 0 && key.name === "backspace") {
      key.preventDefault()
      setShellMode(false)
      return
    }

    if (promptFocused && !shellMode && key.sequence === "?" && curVal.length === 0) {
      key.preventDefault()
      setShowHelp((v) => !v)
    }
  })

  const paletteOptions: PaletteOption[] =
    paletteMode === "slash"
      ? SLASH_COMMANDS.filter((c) => c.cmd.startsWith(paletteQuery))
      : paletteMode === "file"
        ? [
            { cmd: "@zig/llm/responses.zig", desc: "Responses API streaming client" },
            { cmd: "@zig/agent/loop.zig", desc: "Agent loop (model ↔ python_repl)" },
            { cmd: "@zig/daemon/server.zig", desc: "Unix socket daemon" },
            { cmd: "@python/ptc_worker/runtime.py", desc: "Persistent Python REPL" },
            { cmd: "@docs/DESIGN.md", desc: "Core design specification" },
          ].filter((f) => f.cmd.startsWith(paletteQuery))
        : []

  const bgRunningCount = bgTasks.filter((t) => t.status === "running").length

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
          text: `Saved API config (~/.pylon/config.json): model=${String(p.model ?? modelName)} · base_url=${String(p.base_url ?? configSnap.base_url)} · api_key=${p.has_api_key ? String(p.api_key_masked ?? "set") : "NOT SET"}`,
          tone: p.has_api_key ? "success" : "warn",
        },
      ])
    } catch {
      setEntries((prev) => [
        ...prev,
        {
          id: `cfg-err-${Date.now()}`,
          kind: "system",
          text: "Failed to confirm /config with pylond (daemon may be stale or disconnected). Restart pylond and retry.",
          tone: "error",
        },
      ])
    }
  }

  const projectName = basename(workspace) || workspace

  return (
    <box
      flexDirection="column"
      height="100%"
      onMouseDown={(event) => {
        if (event.button !== 0) return
        if (event.target === textareaRef.current) return
        focusPromptIfActive()
      }}
    >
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
              ptcViewMode={ptcViewMode}
              thinkingExpanded={thinkingExpanded}
              spinnerChar={SPINNER[spinnerIdx] ?? "⠋"}
              modelName={modelName}
              cwd={workspace}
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
          clientRef.current?.attachSession(sid)
          setShowSessions(false)
        }}
        onCreateNew={() => {
          clientRef.current?.createSession("New PTC Session")
          setShowSessions(false)
        }}
      />

      <RewindModal
        visible={showRewind}
        turns={turns}
        restoreFiles={rewindRestoreFiles}
        onRewind={(turnId) => {
          clientRef.current?.undo(turnId, rewindRestoreFiles)
          setShowRewind(false)
        }}
      />

      <RefineModal
        visible={showRefine}
        proposals={proposals}
        syntaxStyle={syntaxStyle}
        onApply={(p) => clientRef.current?.applyRefine(p.id)}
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
        selectedChoice={approvalChoice}
        cellExpanded={cellExpanded}
        rejectMode={rejectMode}
        rejectReason={rejectReason}
        syntaxStyle={syntaxStyle}
      />

      <BackgroundTasksPanel
        visible={showBgPanel}
        focused={approvals.length === 0 && !showConfig && !showRefine && !showSessions && !showRewind && !showRlm}
        tasks={bgTasks}
        toast={bgToast}
        onKill={(id) => clientRef.current?.killBgTask(id)}
      />

      <HelpOverlay visible={showHelp} />

      {approvals.length === 0 ? (
        <PromptBox
          textareaRef={textareaRef}
          focused={promptFocused}
          streaming={streaming}
          spinnerChar={SPINNER[spinnerIdx] ?? "⠋"}
          shellMode={shellMode}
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
      ) : null}

      <StatusBar
        sessionId={sessionId}
        modelName={modelName}
        projectName={projectName}
        connState={connState}
        varsCount={vars.length}
        bgRunningCount={bgRunningCount}
        skillsCount={skillsCount}
        mode={mode}
        sandbox={sandbox}
        ctxPercent={ctxPercent}
        width={width}
        shellMode={shellMode}
      />
    </box>
  )
}

if (import.meta.main) {
  const renderer = await createCliRenderer({ exitOnCtrlC: true })
  createRoot(renderer).render(<App />)
}
