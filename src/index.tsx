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
import { clipboardImage, imageFromPaste, type PastedImage } from "./client/image-paste"
import { handleCliArgs } from "./client/cli"
import type { LongTasksState } from "./client/long-tasks"
import { TASK_COMMANDS, describeTasks, runTaskCommand } from "./client/task-commands"
import { DaemonClient, type ConnectionState } from "./client/daemon-client"
import type {
  BackgroundTaskInfo,
  ConfigSnapshot,
  DaemonEnvelope,
  McpState,
  McpTrustRequest,
  PendingApproval,
  PermissionMode,
  PyVarInfo,
  RefineProposal,
  RlmNode,
  RestoreResult,
  SandboxBackend,
  SessionInfo,
  SkillsState,
  SkillVisibilityScope,
  TurnInfo,
  TimelineEntry,
} from "./client/protocol"
import { nextPermissionMode } from "./client/protocol"
import { BackgroundTasksPanel } from "./components/BackgroundTasksPanel"
import { ModelPicker } from "./components/ModelPicker"
import { ConfigModal } from "./components/ConfigModal"
import {
  DiffApprovalModal,
  McpTrustModal,
  getApprovalOptionCount,
  isCellApproval,
  isMcpApproval,
  isReadApproval,
  isShellApproval,
} from "./components/DiffApprovalModal"
import { HelpOverlay } from "./components/HelpOverlay"
import { McpPanel } from "./components/McpPanel"
import { type PaletteOption, PromptBox } from "./components/PromptBox"
import { RefineModal } from "./components/RefineModal"
import { RewindModal } from "./components/RewindModal"
import { SessionsModal } from "./components/SessionsModal"
import { SkillsPanel, nextSkillScope, nextSkillVisibility } from "./components/SkillsPanel"
import { StatusBar } from "./components/StatusBar"
import { SubagentPanel } from "./components/SubagentPanel"
import { createTuiSyntaxStyle } from "./components/theme"
import { type PtcViewMode, Timeline } from "./components/Timeline"
import { WorkspaceHeader } from "./components/WorkspaceHeader"
import { VarsDrawer } from "./components/VarsDrawer"

export const SLASH_COMMANDS: PaletteOption[] = [
  { cmd: "/config", desc: "Configure Base URL and API key" },
  { cmd: "/models", desc: "Browse and select a model" },
  { cmd: "/vars", desc: "Toggle Python 3.12 persistent namespace inspector" },
  { cmd: "/tasks", desc: "Toggle Background Tasks & Subagents panel (Ctrl+B)" },
  { cmd: "/sessions", desc: "List pylond sessions (attach / create)" },
  { cmd: "/skills", desc: "Inspect & toggle discovered Skills (auto/manual/model/off)" },
  { cmd: "/mcp", desc: "Inspect & manage MCP servers, tools, and trust" },
  { cmd: "/refine", desc: "Propose Continual Harness Skills / Memory diffs" },
  { cmd: "/compact", desc: "Compact earlier conversation (preserves Python vars)" },
  { cmd: "/undo", desc: "Undo the last turn: conversation, Python vars and workspace files" },
  { cmd: "/redo", desc: "Redo what the last /undo took back" },
  { cmd: "/rewind", desc: "Pick a turn and go back to before it" },
  { cmd: "/clear", desc: "Start a fresh session (the current one is kept in /sessions)" },
  { cmd: "/rlm", desc: "Open RLM Subagent tree & drill-down view" },
  { cmd: "/reset", desc: "Alias of /clear" },
  ...TASK_COMMANDS,
  { cmd: "/detach", desc: "Detach TUI (keeps pylond & Python kernel alive)" },
]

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
  const [mode, setMode] = useState<PermissionMode>("ask")
  const [sandbox, setSandbox] = useState<SandboxBackend | null>(null)
  const [modelName, setModelName] = useState("")
  const [skillsCount, setSkillsCount] = useState(0)
  const [skillsTotal, setSkillsTotal] = useState(0)
  const [skillsState, setSkillsState] = useState<SkillsState | null>(null)
  const [mcpReady, setMcpReady] = useState(0)
  const [mcpEnabled, setMcpEnabled] = useState(0)
  const [mcpFailed, setMcpFailed] = useState(0)
  const [mcpState, setMcpState] = useState<McpState | null>(null)
  const [trustQueue, setTrustQueue] = useState<McpTrustRequest[]>([])
  const [trustChoice, setTrustChoice] = useState<0 | 1>(0)
  const [ctxPercent, setCtxPercent] = useState(0)
  const [streaming, setStreaming] = useState(false)
  const [spinnerIdx, setSpinnerIdx] = useState(0)

  const requestedTaskState = useRef(false)
  const taskState = useRef<LongTasksState | undefined>(undefined)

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
  const [showSkills, setShowSkills] = useState(false)
  const [skillsIdx, setSkillsIdx] = useState(0)
  const [skillsScope, setSkillsScope] = useState<SkillVisibilityScope>("session")
  const [skillsExpanded, setSkillsExpanded] = useState(false)
  const [showMcp, setShowMcp] = useState(false)
  const [mcpIdx, setMcpIdx] = useState(0)
  const [mcpToolsExpanded, setMcpToolsExpanded] = useState(false)
  const [configCommand, setConfigCommand] = useState<"/config" | "/models" | null>(null)
  const [showHelp, setShowHelp] = useState(false)

  const [configSnap, setConfigSnap] = useState<ConfigSnapshot>({
    base_url: "https://api.openai.com/v1",
    model: "",
    has_api_key: false,
    api_key_masked: "",
  })
  const modelRequest = useRef<string | null>(null)
  const [models, setModels] = useState<string[]>([])
  const [reasoningLevels, setReasoningLevels] = useState<Record<string, string[]>>({})
  const [modelStatus, setModelStatus] = useState("")

  const [diffView, setDiffView] = useState<"unified" | "split">("unified")
  const [cellExpanded, setCellExpanded] = useState(false)
  const [approvalChoice, setApprovalChoice] = useState<0 | 1 | 2>(0)
  const [rejectMode, setRejectMode] = useState(false)
  const [rejectReason, setRejectReason] = useState("")

  const [pasteChips, setPasteChips] = useState<Array<{ id: number; lines?: number; bytes: number; text?: string; imageUrl?: string }>>([])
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

  function notice(text: string, tone: "info" | "error" = "info") {
    setEntries(prev => [...prev, { id: crypto.randomUUID(), kind: "system", text, tone }])
  }

  function handleDaemonEvent(ev: DaemonEnvelope) {
    const p = ev.payload ?? {}
    switch (ev.type) {
      case "session.attached": {
        // A (re)attach replays the whole session: start from a clean slate.
        if (typeof p.session_id === "string") {
          attachedRef.current = p.session_id
        }
        requestedTaskState.current = false
        taskState.current = undefined
        pendingDraft.current = null
        setEntries([])
        setVars([])
        setApprovals([])
        setTrustQueue([])
        setRlmNodes([])
        setSelectedRlmId(null)
        break
      }
      case "session.snapshot": {
        if (typeof p.workspace === "string") setWorkspace(p.workspace)
        if (typeof p.mode === "string") setMode(p.mode as PermissionMode)
        if (typeof p.sandbox === "string") setSandbox(p.sandbox as SandboxBackend)
        if (typeof p.model === "string") setModelName(p.model)
        if (typeof p.skills_model_visible === "number") setSkillsCount(p.skills_model_visible)
        else if (typeof p.skills_count === "number") setSkillsCount(p.skills_count)
        if (typeof p.skills_total === "number") setSkillsTotal(p.skills_total)
        if (typeof p.mcp_ready === "number") setMcpReady(p.mcp_ready)
        if (typeof p.mcp_enabled === "number") setMcpEnabled(p.mcp_enabled)
        if (typeof p.mcp_failed === "number") setMcpFailed(p.mcp_failed)
        if (typeof p.busy === "boolean") setStreaming(p.busy)
        if (p.kernel_alive === true) clientRef.current?.requestVars()
        updateCtx(p)
        break
      }
      case "llm.usage": {
        updateCtx(p)
        break
      }
      case "long_tasks.state": {
        const next = ev.payload as LongTasksState
        const previous = taskState.current
        const changedGoal = next.goal && previous?.goal?.status !== next.goal.status
        const finishedJob = next.schedules.some(job =>
          previous?.schedules.some(old => old.id === job.id && old.status === "running" && job.status !== "running"))
        if (requestedTaskState.current || changedGoal || finishedJob) notice(describeTasks(next))
        requestedTaskState.current = false
        taskState.current = next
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
          mcp_server: typeof p.mcp_server === "string" ? p.mcp_server : undefined,
          mcp_tool: typeof p.mcp_tool === "string" ? p.mcp_tool : undefined,
          mcp_description: typeof p.description === "string" ? p.description : undefined,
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
        const mcpEffects = Array.isArray(r.mcp_side_effects) && r.mcp_side_effects.length > 0
          ? ` Non-read-only MCP calls were NOT rolled back: ${r.mcp_side_effects.map((e) => `${e.server}.${e.tool}`).join(", ")}.`
          : ""
        setEntries((prev) => [
          ...prev,
          {
            id: `rst-${ev.seq}-${Date.now()}`,
            kind: "system",
            text: `${r.op === "redo" ? "Redo" : "Undo"} done — ${files}; ${kernel}.${r.redo_available ? " /redo is available." : ""}${mcpEffects}`,
            tone: mcpEffects ? "warn" : "success",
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
      case "skills.state": {
        const st = p as SkillsState
        setSkillsState(st)
        if (typeof st.model_visible === "number") setSkillsCount(st.model_visible)
        if (typeof st.total === "number") setSkillsTotal(st.total)
        if (typeof st.applied === "string") {
          setEntries((prev) => [
            ...prev,
            { id: `ref-${ev.seq}-${Date.now()}`, kind: "system", text: `Applied harness proposal → ${st.applied}`, tone: "success" },
          ])
        }
        break
      }
      case "skill.loaded": {
        const name = String(p.name ?? "")
        const source = String(p.source ?? "")
        const via = String(p.via ?? "model")
        setEntries((prev) => [
          ...prev,
          { id: `sk-${ev.seq}-${Date.now()}`, kind: "skill", name, source, via },
        ])
        break
      }
      case "mcp.state": {
        const st = p as McpState
        setMcpState(st)
        setMcpReady(Number(st.ready ?? 0))
        setMcpEnabled(Number(st.enabled ?? 0))
        setMcpFailed(Number(st.failed ?? 0))
        break
      }
      case "mcp.trust_request": {
        const req: McpTrustRequest = {
          server: String(p.server ?? ""),
          transport: String(p.transport ?? "stdio"),
          command: typeof p.command === "string" ? p.command : undefined,
          url: typeof p.url === "string" ? p.url : undefined,
        }
        if (req.server) {
          setTrustChoice(0)
          setTrustQueue((prev) => [...prev.filter((t) => t.server !== req.server), req])
        }
        break
      }
      case "mcp.call_start": {
        const callId = String(p.id ?? `mcp-${ev.seq}`)
        setEntries((prev) => [
          ...prev,
          {
            id: `mcp-${callId}`,
            kind: "mcp",
            callId,
            server: String(p.server ?? ""),
            tool: String(p.tool ?? ""),
            argsSummary: String(p.args_summary ?? ""),
            readOnly: Boolean(p.read_only),
            durationMs: null,
            ok: null,
            error: "",
          },
        ])
        break
      }
      case "mcp.call_end": {
        const callId = String(p.id ?? "")
        const durationMs = Number(p.duration_ms ?? 0)
        const ok = Boolean(p.ok)
        const error = String(p.error ?? "")
        setEntries((prev) => {
          const idx = prev.findIndex((e) => e.kind === "mcp" && e.callId === callId)
          if (idx >= 0) {
            return prev.map((e, i) =>
              i === idx && e.kind === "mcp" ? { ...e, durationMs, ok, error } : e,
            )
          }
          return [
            ...prev,
            {
              id: `mcp-${callId || ev.seq}-${Date.now()}`,
              kind: "mcp",
              callId: callId || `mcp-${ev.seq}`,
              server: String(p.server ?? ""),
              tool: String(p.tool ?? ""),
              argsSummary: String(p.args_summary ?? ""),
              readOnly: Boolean(p.read_only),
              durationMs,
              ok,
              error,
            },
          ]
        })
        break
      }
      case "config.models.result": {
        if (!modelRequest.current || p.request_id !== modelRequest.current) break
        modelRequest.current = null
        setModels(p.error ? [] : p.models)
        setReasoningLevels(p.reasoning_levels ?? {})
        setModelStatus(p.error ? `${p.error} · Ctrl+R to retry` : p.models.length ? "" : "No models returned · enter a model ID")
        break
      }
      case "config.snapshot": {
        const snap: ConfigSnapshot = {
          base_url: String(p.base_url ?? "https://api.openai.com/v1"),
          model: String(p.model ?? ""),
          reasoning_effort: p.reasoning_effort,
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
        requestedTaskState.current = false
        if (p.message === "Unknown command: config.models.list" && modelRequest.current) {
          modelRequest.current = null
          setModelStatus("Restart with the current pylond to load models, or enter a model ID.")
          break
        }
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
    approvals.length === 0 &&
    trustQueue.length === 0 &&
    !showBgPanel &&
    !showSessions &&
    !showRewind &&
    !showRefine &&
    !showSkills &&
    !showMcp &&
    !showRlm &&
    !configCommand &&
    !rejectMode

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

  function attachImage(image: PastedImage) {
    setPasteChips((prev) => [...prev, { ...image, id: (prev.at(-1)?.id ?? 0) + 1 }])
  }

  usePaste((event) => {
    if (!promptFocused || shellMode) return
    const image = imageFromPaste(event.bytes)
    if (image) {
      event.preventDefault()
      attachImage(image)
      return
    }
    const pastedText = Buffer.from(event.bytes).toString("utf8")
    const lineCount = pastedText.split("\n").length
    if (lineCount > 4) {
      event.preventDefault()
      setPasteChips((prev) => [
        ...prev,
        {
          id: (prev.at(-1)?.id ?? 0) + 1,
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

  function runSlashCommand(cmd: string, args = "") {
    void dispatchSlash(cmd, args).catch(err => notice(String(err), "error"))
  }

  async function dispatchSlash(cmd: string, args: string) {
    const client = clientRef.current
    if (TASK_COMMANDS.some(c => c.cmd === cmd)) {
      if (!client) throw new Error("Connect to pylond first.")
      runTaskCommand(client, cmd, args)
      requestedTaskState.current = true
      return
    }
    if (cmd === "/config" || cmd === "/models") {
      if (connState === "connected") client?.getConfig()
      if (cmd === "/models") refreshModels()
      setConfigCommand(cmd)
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
    if (cmd === "/skills") {
      setShowSkills((v) => !v)
      setSkillsExpanded(false)
      client?.skillsList()
      return
    }
    if (cmd === "/mcp") {
      setShowMcp((v) => !v)
      setMcpToolsExpanded(false)
      client?.mcpList()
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
    if (!shellMode && !pasteChips.some((p) => p.imageUrl) && text.startsWith("/")) {
      const spaceIdx = text.search(/\s/)
      const head = spaceIdx === -1 ? text : text.slice(0, spaceIdx)
      const restArgs = spaceIdx === -1 ? "" : text.slice(spaceIdx + 1).trim()
      const builtin = SLASH_COMMANDS.find(c => c.cmd === head)
      if (builtin) {
        if (restArgs && !builtin.takesArgs) return notice(`${head} takes no arguments.`, "error")
        textareaRef.current?.clear()
        setPaletteMode(null)
        runSlashCommand(head, restArgs)
        return
      }
      if (head.startsWith("/skill:") && head.length > 7) {
        if (streaming || pendingDraft.current || connState !== "connected") return
        const skillName = head.slice(7)
        pendingDraft.current = { text: raw, chips: pasteChips, shell: false }
        setPaletteMode(null)
        clientRef.current?.skillInvoke(skillName, restArgs)
        return
      }
      if (!SLASH_COMMANDS.some((c) => c.cmd === head)) {
        const matchedSkill = userVisibleSkills.find((sk) => `/${sk.name}` === head)
        if (matchedSkill) {
          if (streaming || pendingDraft.current || connState !== "connected") return
          pendingDraft.current = { text: raw, chips: pasteChips, shell: false }
          setPaletteMode(null)
          clientRef.current?.skillInvoke(matchedSkill.name, restArgs)
          return
        }
      }
    }
    if (!text && (shellMode || pasteChips.length === 0)) return
    if (streaming || pendingDraft.current || connState !== "connected") return

    pendingDraft.current = { text: raw, chips: pasteChips, shell: shellMode }
    setPaletteMode(null)
    if (shellMode) clientRef.current?.execShell(text)
    else {
      const combined = [...pasteChips.map((p) => p.text), text].filter(Boolean).join("\n\n")
      clientRef.current?.submitPrompt(combined, pasteChips.flatMap((p) => p.imageUrl ? [p.imageUrl] : []))
    }
  }

  useKeyboard((key) => {
    const activeApproval = approvals[0]

    if (promptFocused && !shellMode && key.ctrl && key.name === "v") {
      key.preventDefault()
      try {
        attachImage(clipboardImage())
      } catch (err) {
        setEntries((prev) => [...prev, { id: `clipboard-${Date.now()}`, kind: "system", text: String(err), tone: "warn" }])
      }
      return
    }
    if (configCommand) return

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
      if (trustQueue[0]) {
        key.preventDefault()
        const req = trustQueue[0]
        clientRef.current?.mcpTrust(req.server, "reject")
        setTrustQueue((prev) => prev.slice(1))
        setTrustChoice(0)
        return
      }
      if (showHelp) return setShowHelp(false)
      if (selectedRlmId) return setSelectedRlmId(null)
      if (showRlm) return setShowRlm(false)
      if (showSessions) return setShowSessions(false)
      if (showRewind) return setShowRewind(false)
      if (showRefine) return setShowRefine(false)
      if (showSkills) return setShowSkills(false)
      if (showMcp) return setShowMcp(false)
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

      if ((isCellApproval(activeApproval.kind) || isMcpApproval(activeApproval.kind)) && key.name === "e") {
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
        if (key.name === "a" && (activeApproval.diff.length > 0 || isMcpApproval(activeApproval.kind)) && optCount === 3) {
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

    // 5b. Project MCP trust prompt modal
    if (!activeApproval && trustQueue[0]) {
      const req = trustQueue[0]
      const resolveTrust = (allow: boolean) => {
        clientRef.current?.mcpTrust(req.server, allow ? "allow" : "reject")
        setTrustQueue((prev) => prev.slice(1))
        setTrustChoice(0)
      }
      if (key.name === "up" || key.name === "down") {
        key.preventDefault()
        setTrustChoice((c) => (c === 0 ? 1 : 0))
        return
      }
      if (key.name === "return" || key.name === "enter") {
        key.preventDefault()
        resolveTrust(trustChoice === 0)
        return
      }
      if (key.sequence === "1") {
        key.preventDefault()
        resolveTrust(true)
        return
      }
      if (key.sequence === "2") {
        key.preventDefault()
        resolveTrust(false)
        return
      }
      return
    }

    // 5c. Skills & MCP panel navigation
    if (showSkills) {
      const list = skillsState?.skills ?? []
      if (key.name === "up") {
        key.preventDefault()
        if (list.length > 0) setSkillsIdx((i) => (i - 1 + list.length) % list.length)
        return
      }
      if (key.name === "down") {
        key.preventDefault()
        if (list.length > 0) setSkillsIdx((i) => (i + 1) % list.length)
        return
      }
      if (key.name === "s") {
        setSkillsScope((sc) => nextSkillScope(sc))
        return
      }
      if (key.name === "d") {
        setSkillsExpanded((v) => !v)
        return
      }
      if (key.sequence === "*") {
        const allManualOrOff = list.length > 0 && list.every((sk) => sk.visibility === "manual" || sk.visibility === "off")
        clientRef.current?.skillsSetVisibility("*", allManualOrOff ? "auto" : "manual", skillsScope)
        return
      }
      if (key.name === "v" || key.name === "return" || key.name === "enter") {
        key.preventDefault()
        const sk = list[Math.min(skillsIdx, Math.max(0, list.length - 1))]
        if (sk) clientRef.current?.skillsSetVisibility(sk.name, nextSkillVisibility(sk.visibility), skillsScope)
        return
      }
    }

    if (showMcp) {
      const srvs = mcpState?.servers ?? []
      const cur = srvs[Math.min(mcpIdx, Math.max(0, srvs.length - 1))]
      if (key.name === "up") {
        key.preventDefault()
        if (srvs.length > 0) setMcpIdx((i) => (i - 1 + srvs.length) % srvs.length)
        return
      }
      if (key.name === "down") {
        key.preventDefault()
        if (srvs.length > 0) setMcpIdx((i) => (i + 1) % srvs.length)
        return
      }
      if (key.name === "t" || key.name === "return" || key.name === "enter") {
        key.preventDefault()
        setMcpToolsExpanded((v) => !v)
        return
      }
      if (cur && key.name === "e") {
        clientRef.current?.mcpSetEnabled(cur.name, !cur.enabled)
        return
      }
      if (cur && key.name === "r") {
        clientRef.current?.mcpReconnect(cur.name)
        return
      }
      if (cur && cur.source === "project" && key.name === "a") {
        clientRef.current?.mcpTrust(cur.name, "allow")
        setTrustQueue((prev) => prev.filter((t) => t.server !== cur.name))
        return
      }
      if (cur && cur.source === "project" && key.name === "x") {
        clientRef.current?.mcpTrust(cur.name, "reject")
        setTrustQueue((prev) => prev.filter((t) => t.server !== cur.name))
        return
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
          if (SLASH_COMMANDS.some((c) => c.cmd === selected.cmd && !c.takesArgs)) {
            textareaRef.current?.clear()
            setPaletteMode(null)
            runSlashCommand(selected.cmd)
          } else {
            textareaRef.current?.setText(`${selected.cmd} `)
            textareaRef.current?.gotoBufferEnd()
            setPaletteMode(null)
          }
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

    if (promptFocused && !shellMode && !curVal && pasteChips.at(-1)?.imageUrl && key.name === "backspace") {
      key.preventDefault()
      setPasteChips((prev) => prev.slice(0, -1))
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

  const userVisibleSkills = useMemo(
    () =>
      (skillsState?.skills ?? []).filter(
        (sk) => sk.valid && !sk.shadowed_by && (sk.visibility === "auto" || sk.visibility === "manual"),
      ),
    [skillsState],
  )

  const slashSkillOptions: PaletteOption[] = useMemo(() => {
    const builtinCmds = new Set(SLASH_COMMANDS.map((c) => c.cmd))
    return userVisibleSkills.map((sk) => ({
      cmd: builtinCmds.has(`/${sk.name}`) ? `/skill:${sk.name}` : `/${sk.name}`,
      desc: `${sk.argument_hint ? `${sk.argument_hint} · ` : ""}${sk.description || sk.source}`,
    }))
  }, [userVisibleSkills])

  const paletteOptions: PaletteOption[] =
    paletteMode === "slash"
      ? [...SLASH_COMMANDS, ...slashSkillOptions].filter((c) => c.cmd.startsWith(paletteQuery))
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

  function refreshModels() {
    const request_id = crypto.randomUUID()
    modelRequest.current = request_id
    setModels([])
    setReasoningLevels({})
    if (connState !== "connected" || !clientRef.current) {
      setModelStatus("Daemon disconnected · Ctrl+R to retry")
      return
    }
    setModelStatus("Loading models…")
    clientRef.current.listModels({ request_id })
  }

  function closeConfig() {
    modelRequest.current = null
    setConfigCommand(null)
  }

  async function saveConfigFromModal(cfg: Parameters<DaemonClient["setConfig"]>[0]) {
    const client = clientRef.current
    if (!client || connState !== "connected") {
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
    client.setConfig(cfg)
    closeConfig()

    try {
      const ev = await ackPromise
      const p = ev.payload ?? {}
      setEntries((prev) => [
        ...prev,
        {
          id: `cfg-${Date.now()}`,
          kind: "system",
          text: `Saved API config (~/.pylon/config.json): model=${String(p.model ?? modelName)} · effort=${String(p.reasoning_effort ?? "default")} · base_url=${String(p.base_url ?? configSnap.base_url)} · api_key=${p.has_api_key ? String(p.api_key_masked ?? "set") : "NOT SET"}`,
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

  const stackedVars = width < 100 // 30 columns for variables, 70 for the conversation.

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
      <WorkspaceHeader workspace={workspace} modelName={modelName} />
      <box flexDirection={stackedVars ? "column" : "row"} flexGrow={1} flexBasis={0} minHeight={0}>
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
              syntaxStyle={syntaxStyle}
            />
          )}
        </box>

        <VarsDrawer visible={showVars} vars={vars} compact={stackedVars} />
      </box>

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

      <SkillsPanel
        visible={showSkills}
        skillsState={skillsState}
        selectedIndex={skillsIdx}
        scope={skillsScope}
        expanded={skillsExpanded}
      />

      <McpPanel
        visible={showMcp}
        mcpState={mcpState}
        selectedIndex={mcpIdx}
        expandedTools={mcpToolsExpanded}
      />

      {configCommand === "/models" && <ModelPicker
        config={configSnap}
        models={models}
        reasoningLevels={reasoningLevels}
        modelStatus={modelStatus}
        onRefresh={refreshModels}
        onSave={saveConfigFromModal}
        onClose={closeConfig}
      />}
      {configCommand === "/config" && <ConfigModal
        config={configSnap}
        onSave={saveConfigFromModal}
        onClose={closeConfig}
      />}

      <DiffApprovalModal
        queue={approvals}
        diffView={diffView}
        selectedChoice={approvalChoice}
        cellExpanded={cellExpanded}
        rejectMode={rejectMode}
        rejectReason={rejectReason}
        syntaxStyle={syntaxStyle}
      />

      <McpTrustModal
        queue={approvals.length === 0 ? trustQueue : []}
        selectedChoice={trustChoice}
      />

      <BackgroundTasksPanel
        visible={showBgPanel}
        focused={approvals.length === 0 && trustQueue.length === 0 && !configCommand && !showRefine && !showSkills && !showMcp && !showSessions && !showRewind && !showRlm}
        tasks={bgTasks}
        toast={bgToast}
        onKill={(id) => clientRef.current?.killBgTask(id)}
      />

      <HelpOverlay visible={showHelp} />

      {!configCommand && approvals.length === 0 && trustQueue.length === 0 ? (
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
              const bareLoop = cmd === "/loop" && textareaRef.current?.plainText === cmd
              if (bareLoop || SLASH_COMMANDS.some((c) => c.cmd === cmd && !c.takesArgs)) {
                textareaRef.current?.clear()
                setPaletteMode(null)
                runSlashCommand(cmd)
              } else {
                textareaRef.current?.setText(`${cmd} `)
                textareaRef.current?.gotoBufferEnd()
                setPaletteMode(null)
              }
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
        connState={connState}
        varsCount={vars.length}
        bgRunningCount={bgRunningCount}
        skillsCount={skillsCount}
        skillsTotal={skillsTotal}
        mcpReady={mcpReady}
        mcpEnabled={mcpEnabled}
        mcpFailed={mcpFailed}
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
  if (await handleCliArgs()) {
    process.exit(0)
  }
  const renderer = await createCliRenderer({ exitOnCtrlC: true })
  createRoot(renderer).render(<App />)
}
