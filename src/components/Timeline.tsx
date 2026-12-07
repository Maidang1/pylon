/** @jsxImportSource @opentui/react */
import type { SyntaxStyle } from "@opentui/core"
import { memo, useState } from "react"
import type { TimelineEntry } from "../client/protocol"
import { onLeftClick } from "./mouse"
import { useSpinnerChar } from "./spinner"
import { TUI_COLORS } from "./theme"

export type PtcViewMode = "summary" | "steps" | "code"
export type PtcTimelineEntry = Extract<TimelineEntry, { kind: "ptc" }>

export interface TimelineProps {
  entries: TimelineEntry[]
  ptcViewMode?: PtcViewMode
  collapsedPtc?: boolean
  thinkingExpanded: boolean
  /** A turn is running: the last block may still be streaming. */
  streaming?: boolean
  syntaxStyle: SyntaxStyle
}

type RenderBlock =
  | { kind: "single"; entry: TimelineEntry }
  | { kind: "ptc_group"; id: string; entries: PtcTimelineEntry[]; thinking: Extract<TimelineEntry, { kind: "thinking" }> | null }

// A global shortcut resets local disclosures for the affected entry types.
function entryViewKey(entry: TimelineEntry, mode: PtcViewMode, thinkingExpanded: boolean): string {
  if (entry.kind === "thinking") return `${entry.id}:${thinkingExpanded}`
  if (entry.kind === "shell" || entry.kind === "mcp") return `${entry.id}:${mode}`
  return entry.id
}

function truncateText(text: string, maxLen: number): string {
  if (text.length <= maxLen) return text
  return `${text.slice(0, Math.max(0, maxLen - 3))}...`
}

export function summarizePtcCode(code: string): string {
  const regex = /\b((?:fs|edit|search|sh|rlm|harness|skills|mcp)\.[a-z_]+(?:\.[a-z_]+)?\([^)\n]*\)?)/g
  const matches: string[] = []
  let match: RegExpExecArray | null
  while ((match = regex.exec(code)) !== null && matches.length < 2) {
    const cleaned = match[1]!.replace(/\s+/g, " ").trim()
    matches.push(truncateText(cleaned, 48))
  }
  if (matches.length > 0) {
    return truncateText(matches.join(", "), 72)
  }

  const firstCodeLine = code
    .split("\n")
    .map((line) => line.trim())
    .find((line) => line.length > 0 && !line.startsWith("#"))
  if (firstCodeLine) {
    return truncateText(firstCodeLine, 68)
  }
  return "python_repl"
}

export function summarizePtcGroup(entries: PtcTimelineEntry[], hasThinking = false): string {
  let reads = 0
  let searches = 0
  let edits = 0
  let shells = 0
  let spawnedSubagents = 0
  let countsComplete = true
  let hasRlmActivity = false

  for (const entry of entries) {
    reads += entry.code.match(/\bfs\.(?:read|list)\s*\(/g)?.length ?? 0
    searches += entry.code.match(/\bsearch\.(?:glob|grep)\s*\(/g)?.length ?? 0
    edits += entry.code.match(/\b(?:edit\.(?:replace|create)|fs\.write)\s*\(/g)?.length ?? 0
    shells += entry.code.match(/\bsh\.(?:run|bg)\s*\(/g)?.length ?? 0
    if (entry.ok === null || entry.spawnedSubagents === undefined) countsComplete = false
    else spawnedSubagents += entry.spawnedSubagents
    if (!entry.spawnedSubagents && entry.code.includes("rlm")) {
      // Ignore examples inside child prompts and comments when identifying RLM activity.
      const source = entry.code.replace(/#.*|("""|'''|'|")(?:\\[\s\S]|(?!\1)[^\\])*?(?:\1|$)/g, " ")
      if (/\brlm\s*\.\s*(?:spawn|gather)\s*\(/.test(source)) hasRlmActivity = true
    }
  }

  const parts: string[] = []
  if (reads > 0) parts.push(`read ${reads} ${reads === 1 ? "file" : "files"}`)
  if (searches > 0) parts.push(`searched ${searches} ${searches === 1 ? "time" : "times"}`)
  if (edits > 0) parts.push(`edited ${edits} ${edits === 1 ? "file" : "files"}`)
  if (shells > 0) parts.push(`ran ${shells} ${shells === 1 ? "command" : "commands"}`)
  if (spawnedSubagents > 0 || hasRlmActivity) {
    parts.push(
      countsComplete
        ? `spawned ${spawnedSubagents} ${spawnedSubagents === 1 ? "subagent" : "subagents"}`
        : "RLM activity",
    )
  }

  const summary =
    parts.length > 0
      ? parts.join(", ")
      : `ran ${entries.length} python ${entries.length === 1 ? "step" : "steps"}`

  const combined = hasThinking ? `thought, ${summary}` : summary
  return combined.charAt(0).toUpperCase() + combined.slice(1)
}

function groupTimelineEntries(entries: TimelineEntry[], foldThinkingIntoPtc: boolean): RenderBlock[] {
  const blocks: RenderBlock[] = []
  let currentGroup: PtcTimelineEntry[] = []
  let pendingThinking: Extract<TimelineEntry, { kind: "thinking" }> | null = null

  const flushPendingThinking = () => {
    if (!pendingThinking) return
    blocks.push({ kind: "single", entry: pendingThinking })
    pendingThinking = null
  }

  const flushGroup = () => {
    if (currentGroup.length === 0) return
    blocks.push({
      kind: "ptc_group",
      id: `ptc-grp-${currentGroup[0]!.id}`,
      entries: currentGroup,
      thinking: pendingThinking,
    })
    currentGroup = []
    pendingThinking = null
  }

  for (const entry of entries) {
    if (entry.kind === "ptc") {
      currentGroup.push(entry)
    } else if (entry.kind === "thinking" && foldThinkingIntoPtc && currentGroup.length === 0) {
      flushPendingThinking()
      pendingThinking = entry
    } else {
      flushGroup()
      flushPendingThinking()
      blocks.push({ kind: "single", entry })
    }
  }
  flushGroup()
  flushPendingThinking()
  return blocks
}

function tailStdoutLines(stdout: string, maxLines: number): string {
  const lines = stdout.trimEnd().split("\n")
  return lines.slice(-maxLines).join("\n")
}

const PTC_PREVIEW_ROWS = 4

function RunningStdoutPreview({ stdout, onExpand }: { stdout: string; onExpand: () => void }) {
  return (
    <box
      backgroundColor={TUI_COLORS.surface}
      marginLeft={2}
      paddingX={1}
      maxHeight={PTC_PREVIEW_ROWS}
      overflow="hidden"
      justifyContent="flex-end"
      onMouseUp={onLeftClick(onExpand)}
    >
      <text fg={TUI_COLORS.dim} wrapMode="word" flexShrink={0}>
        {tailStdoutLines(stdout, PTC_PREVIEW_ROWS)}
      </text>
    </box>
  )
}

function previewStdoutLines(stdout: string, maxLines = 3): string {
  const lines = stdout.trimEnd().split("\n")
  if (lines.length <= maxLines) return lines.join("\n")
  return `${lines.slice(0, maxLines).join("\n")}\n… (+${lines.length - maxLines} lines)`
}

function previewShellLines(text: string, full: boolean, maxLines = 10): string {
  const trimmed = text.trimEnd()
  if (full) return trimmed
  const lines = trimmed.split("\n")
  if (lines.length <= maxLines) return lines.join("\n")
  return `${lines.slice(0, maxLines).join("\n")}\n… (+${lines.length - maxLines} lines, ctrl+o to expand)`
}

// Renderables compare props by identity: inline objects would re-apply them
// (and re-layout every markdown table) on each render.
const SCROLL_CONTENT_OPTIONS = { paddingX: 1, paddingTop: 1 }
const MARKDOWN_TABLE_OPTIONS = { style: "columns", borders: false } as const

export function Timeline({
  entries,
  ptcViewMode,
  collapsedPtc = false,
  thinkingExpanded,
  streaming = false,
  syntaxStyle,
}: TimelineProps) {
  const viewMode: PtcViewMode = ptcViewMode ?? (collapsedPtc ? "summary" : "steps")
  const blocks = groupTimelineEntries(entries, viewMode === "summary" && !thinkingExpanded)
  if (blocks.length === 0) {
    return (
      <box flexGrow={1} minHeight={0} overflow="hidden" flexDirection="column" justifyContent="flex-end" paddingX={1}>
        <text fg={TUI_COLORS.fgBright}>Ready.</text>
        <text fg={TUI_COLORS.muted} marginBottom={1} wrapMode="word">/ 命令　 @ 文件　 ! Shell　 ↑/↓ 历史　 Ctrl+V 贴图</text>
      </box>
    )
  }

  const last = blocks[blocks.length - 1]
  return (
    <scrollbox
      focusable={false}
      flexGrow={1}
      minHeight={0}
      stickyScroll
      stickyStart="bottom"
      contentOptions={SCROLL_CONTENT_OPTIONS}
    >
      {blocks.map((block) =>
        block.kind === "ptc_group" ? (
          <PtcGroupBlock
            key={`${block.id}:${viewMode}`}
            entries={block.entries}
            thinking={block.thinking}
            viewMode={viewMode}
            syntaxStyle={syntaxStyle}
          />
        ) : (
          <EntryBlock
            key={entryViewKey(block.entry, viewMode, thinkingExpanded)}
            entry={block.entry}
            viewMode={viewMode}
            thinkingExpanded={thinkingExpanded}
            live={streaming && block === last}
            syntaxStyle={syntaxStyle}
          />
        ),
      )}
    </scrollbox>
  )
}

interface PtcGroupBlockProps {
  entries: PtcTimelineEntry[]
  thinking: Extract<TimelineEntry, { kind: "thinking" }> | null
  viewMode: PtcViewMode
  syntaxStyle: SyntaxStyle
}

// Grouping builds a fresh array each render; the entries inside keep their identity until they change.
function samePtcGroup(a: PtcGroupBlockProps, b: PtcGroupBlockProps): boolean {
  return (
    a.thinking === b.thinking &&
    a.viewMode === b.viewMode &&
    a.syntaxStyle === b.syntaxStyle &&
    a.entries.length === b.entries.length &&
    a.entries.every((entry, i) => entry === b.entries[i])
  )
}

const PtcGroupBlock = memo(function PtcGroupBlock({ entries: group, thinking, viewMode, syntaxStyle }: PtcGroupBlockProps) {
  // null expands the whole group, including steps that arrive while it is open.
  const [openSteps, setOpenSteps] = useState<string[] | null>(viewMode === "code" ? null : [])
  const allOpen = openSteps === null || group.every(step => openSteps.includes(step.id))
  const toggleGroup = onLeftClick(() => setOpenSteps(allOpen ? [] : null))
  function toggleStep(id: string) {
    const open = openSteps ?? group.map(step => step.id)
    setOpenSteps(open.includes(id) ? open.filter(stepId => stepId !== id) : [...open, id])
  }
  const totalMs = group.reduce((sum, item) => sum + item.durationMs, 0)
  const doneCount = group.filter((item) => item.ok !== null).length
  const hasRunning = group.some((item) => item.ok === null)
  const hasError = group.some((item) => item.ok === false || item.error.length > 0)
  const spinnerChar = useSpinnerChar(hasRunning)

  if (viewMode === "summary" && openSteps?.length === 0) {
    const attentionItems = group.filter(
      (item) => item.ok === null || item.ok === false || item.error.length > 0,
    )
    const summaryText = summarizePtcGroup(group, thinking !== null)
    const msPart = totalMs > 0 ? ` · ${totalMs}ms` : ""

    return (
      <box paddingLeft={2} paddingRight={1} marginBottom={1} flexDirection="column" flexShrink={0}>
        <text fg={hasRunning ? TUI_COLORS.cyan : TUI_COLORS.dim} wrapMode="word" onMouseUp={toggleGroup}>
          {`${hasRunning ? `${spinnerChar} ` : ""}Python · ${summaryText}${msPart} (ctrl+o to expand)`}
        </text>

        {attentionItems.map((step, idx) => {
          const isRunning = step.ok === null
          const isErr = step.ok === false || step.error.length > 0
          const stepGlyph = isRunning ? spinnerChar : "✕"
          const stepColor = isRunning ? TUI_COLORS.cyan : TUI_COLORS.red
          return (
            <box key={`${step.id}-attn-${idx}`} flexDirection="column" marginTop={1}>
              <box flexDirection="row" justifyContent="space-between" gap={2} onMouseUp={onLeftClick(() => toggleStep(step.id))}>
                <text fg={stepColor}>{`${stepGlyph} ${summarizePtcCode(step.code)}`}</text>
                <text fg={TUI_COLORS.dim}>{isRunning ? "..." : `${step.durationMs}ms`}</text>
              </box>
              {isErr && step.error.length > 0 ? (
                <box backgroundColor={TUI_COLORS.redBg} marginLeft={2} paddingLeft={1} paddingRight={1}>
                  <text fg={TUI_COLORS.red} wrapMode="word">{step.error}</text>
                </box>
              ) : null}
              {isRunning && step.stdout.length > 0 ? (
                <RunningStdoutPreview stdout={step.stdout} onExpand={() => toggleStep(step.id)} />
              ) : null}
            </box>
          )
        })}
      </box>
    )
  }

  const summaries = group.map((item) => summarizePtcCode(item.code))
  const bulletColor = hasRunning ? TUI_COLORS.cyan : hasError ? TUI_COLORS.red : TUI_COLORS.green
  const headerText = hasRunning
    ? `Python · running (${doneCount}/${group.length})`
    : `Python (${group.length} ${group.length === 1 ? "step" : "steps"} · ${totalMs}ms)`
  const rightHint = viewMode === "code" ? "(ctrl+o to fold)" : "(ctrl+o to expand)"

  return (
    <box paddingRight={1} marginBottom={1} flexDirection="column" flexShrink={0}>
      {thinking && <EntryBlock entry={thinking} viewMode={viewMode} thinkingExpanded={false} live={false} syntaxStyle={syntaxStyle} />}
      <box flexDirection="row" flexShrink={0} onMouseUp={toggleGroup}>
        <text fg={bulletColor} width={2} flexShrink={0}>
          {hasRunning ? `${spinnerChar} ` : "● "}
        </text>
        <box flexDirection="row" justifyContent="space-between" gap={2} flexGrow={1} minWidth={0}>
          <text fg={TUI_COLORS.fgBright}>{headerText}</text>
          <text fg={TUI_COLORS.dim} flexShrink={0}>{`${allOpen ? "▾" : "▸"} ${rightHint}`}</text>
        </box>
      </box>

      {group.map((step, idx) => {
        const isRunning = step.ok === null
        const isErr = step.ok === false || step.error.length > 0
        const glyph = isRunning ? spinnerChar : isErr ? "✕" : "✓"
        const glyphColor = isRunning ? TUI_COLORS.cyan : isErr ? TUI_COLORS.red : TUI_COLORS.green
        const summary = summaries[idx] ?? "python_repl"
        const expanded = openSteps === null || openSteps.includes(step.id)
        const toggle = onLeftClick(() => toggleStep(step.id))
        const showSingleStdout =
          !expanded && group.length === 1 && !isRunning && step.stdout.trim().length > 0

        return (
          <box key={step.id} flexDirection="column" paddingLeft={2} flexShrink={0}>
            <box flexDirection="row" justifyContent="space-between" gap={2} onMouseUp={toggle}>
              <box flexDirection="row" gap={1} minWidth={0} flexShrink={1}>
                <text fg={glyphColor} flexShrink={0}>{glyph}</text>
                <text fg={isErr ? TUI_COLORS.red : TUI_COLORS.fg} wrapMode="word">
                  {summary}
                </text>
              </box>
              <text fg={isRunning ? TUI_COLORS.cyan : TUI_COLORS.dim} flexShrink={0}>
                {isRunning ? "..." : `${step.durationMs}ms`}
              </text>
            </box>

            {expanded ? (
              <box
                backgroundColor={TUI_COLORS.surface}
                marginLeft={2}
                paddingLeft={1}
                paddingRight={1}
                flexDirection="column"
              >
                <code
                  content={step.code}
                  filetype="python"
                  syntaxStyle={syntaxStyle}
                  streaming={isRunning}
                />
                {step.stdout.length > 0 ? (
                  <text fg={step.truncated ? TUI_COLORS.amber : TUI_COLORS.dim} wrapMode="word">
                    {`${step.truncated ? "out [bounded 16KB] ▸ " : "out ▸ "}${step.stdout}`}
                  </text>
                ) : null}
                {step.error.length > 0 ? (
                  <box backgroundColor={TUI_COLORS.redBg} paddingLeft={1} paddingRight={1}>
                    <text fg={TUI_COLORS.red} wrapMode="word">{step.error}</text>
                  </box>
                ) : null}
              </box>
            ) : (
              <>
                {showSingleStdout ? (
                  <box paddingLeft={2} maxHeight={PTC_PREVIEW_ROWS} overflow="hidden" onMouseUp={toggle}>
                    <text fg={TUI_COLORS.dim} wrapMode="word" flexShrink={0}>
                      {`⎿ ${previewStdoutLines(step.stdout)}`}
                    </text>
                  </box>
                ) : null}
                {isErr && step.error.length > 0 ? (
                  <box
                    backgroundColor={TUI_COLORS.redBg}
                    marginLeft={2}
                    paddingLeft={1}
                    paddingRight={1}
                  >
                    <text fg={TUI_COLORS.red} wrapMode="word">{step.error}</text>
                  </box>
                ) : null}
                {isRunning && step.stdout.length > 0 ? (
                  <RunningStdoutPreview stdout={step.stdout} onExpand={() => toggleStep(step.id)} />
                ) : null}
              </>
            )}
          </box>
        )
      })}
    </box>
  )
}, samePtcGroup)

interface EntryBlockProps {
  entry: TimelineEntry
  viewMode: PtcViewMode
  thinkingExpanded: boolean
  /** The block is still being streamed into. */
  live: boolean
  syntaxStyle: SyntaxStyle
}

const EntryBlock = memo(function EntryBlock({ entry, viewMode, thinkingExpanded, live, syntaxStyle }: EntryBlockProps) {
  const [expanded, setExpanded] = useState(entry.kind === "thinking" ? thinkingExpanded : viewMode === "code")
  const toggle = onLeftClick(() => setExpanded(value => !value))
  const spinnerChar = useSpinnerChar(
    (entry.kind === "shell" && entry.exitCode === null) || (entry.kind === "mcp" && entry.ok === null),
  )

  if (entry.kind === "user") {
    return (
      <box
        backgroundColor={TUI_COLORS.userBg}
        marginBottom={1}
        paddingRight={1}
        flexDirection="row"
        gap={1}
        flexShrink={0}
      >
        <text fg={TUI_COLORS.muted} flexShrink={0}>❯</text>
        <text fg={TUI_COLORS.fgBright} wrapMode="word" flexGrow={1}>
          {entry.text}
        </text>
      </box>
    )
  }

  if (entry.kind === "shell") {
    const isRunning = entry.exitCode === null
    const combinedLive = `${entry.stdout}${entry.stderr}`
    const hasStdout = entry.stdout.trim().length > 0
    const hasStderr = entry.stderr.trim().length > 0

    let statusText = `${entry.durationMs}ms`
    let statusColor: string = TUI_COLORS.dim
    if (isRunning) {
      statusText = `${spinnerChar} running`
      statusColor = TUI_COLORS.pink
    } else if (entry.cancelled) {
      statusText = "✕ interrupted"
      statusColor = TUI_COLORS.amber
    } else if (entry.timedOut) {
      statusText = `✕ timeout · ${entry.durationMs}ms`
      statusColor = TUI_COLORS.red
    } else if (entry.exitCode !== 0) {
      statusText = `exit ${entry.exitCode} · ${entry.durationMs}ms`
      statusColor = TUI_COLORS.red
    }

    return (
      <box marginBottom={1} flexDirection="column" flexShrink={0}>
        <box
          onMouseUp={toggle}
          backgroundColor={TUI_COLORS.shellBg}
          paddingRight={1}
          flexDirection="row"
          justifyContent="space-between"
          gap={2}
          flexShrink={0}
        >
          <box flexDirection="row" gap={1} minWidth={0} flexShrink={1}>
            <text fg={TUI_COLORS.pink} flexShrink={0}>!</text>
            <text fg={TUI_COLORS.fgBright} wrapMode="word" flexGrow={1}>
              {entry.command}
            </text>
          </box>
          <text fg={statusColor} flexShrink={0}>{statusText}</text>
        </box>

        <box paddingLeft={2} paddingRight={1} flexDirection="column" flexShrink={0} onMouseUp={expanded ? undefined : toggle}>
          {isRunning ? (
            combinedLive.length > 0 ? (
              <box backgroundColor={TUI_COLORS.surface} paddingLeft={1} paddingRight={1}>
                <text fg={TUI_COLORS.dim} wrapMode="word">{expanded ? combinedLive.trimEnd() : tailStdoutLines(combinedLive, 6)}</text>
              </box>
            ) : null
          ) : (
            <>
              {!hasStdout && !hasStderr ? (
                <text fg={TUI_COLORS.dim}>⎿ (no output)</text>
              ) : null}
              {hasStdout ? (
                <text fg={TUI_COLORS.fg} wrapMode="word">
                  {`⎿ ${previewShellLines(entry.stdout, expanded)}`}
                </text>
              ) : null}
              {hasStderr ? (
                <box backgroundColor={TUI_COLORS.redBg} paddingLeft={1} paddingRight={1}>
                  <text fg={TUI_COLORS.red} wrapMode="word">
                    {previewShellLines(entry.stderr, expanded)}
                  </text>
                </box>
              ) : null}
              {entry.truncated ? (
                <text fg={TUI_COLORS.amber}>[output truncated]</text>
              ) : null}
            </>
          )}
        </box>
      </box>
    )
  }

  if (entry.kind === "thinking") {
    const preview = entry.text.split("\n")[0] ?? entry.text
    const title = expanded ? "▾ Thought" : `▸ Thought · ${truncateText(preview, 64)}`
    return (
      <box paddingLeft={2} paddingRight={1} marginBottom={1} flexDirection="column" flexShrink={0}>
        <text fg={TUI_COLORS.dim} onMouseUp={toggle}>
          {`${title} (ctrl+t to ${thinkingExpanded ? "fold" : "expand"})`}
        </text>
        {expanded ? (
          <box paddingLeft={1}>
            <markdown
              content={entry.text}
              syntaxStyle={syntaxStyle}
              fg={TUI_COLORS.dim}
              streaming={live}
            />
          </box>
        ) : null}
      </box>
    )
  }

  if (entry.kind === "skill") {
    return (
      <box paddingLeft={2} paddingRight={1} marginBottom={1} flexShrink={0}>
        <text fg={TUI_COLORS.purple} wrapMode="word">
          {`✦ Skill loaded: ${entry.name} [${entry.source}, via ${entry.via}]`}
        </text>
      </box>
    )
  }

  if (entry.kind === "mcp") {
    const running = entry.ok === null
    const icon = running ? spinnerChar : entry.ok ? "⚡" : "✗"
    const color = running ? TUI_COLORS.cyan : entry.ok ? TUI_COLORS.green : TUI_COLORS.red
    const durText = entry.durationMs !== null ? ` · ${(entry.durationMs / 1000).toFixed(2)}s` : " · running..."
    const roTag = entry.readOnly ? "ro" : "rw"
    return (
      <box paddingLeft={2} paddingRight={1} marginBottom={1} flexDirection="column" flexShrink={0}>
        <box flexDirection="row" gap={1} flexShrink={0} onMouseUp={entry.argsSummary ? toggle : undefined}>
          <text fg={color} flexShrink={0}>{`${icon} mcp.${entry.server}.${entry.tool}`}</text>
          <text fg={TUI_COLORS.dim} flexShrink={0}>{`[${roTag}]${durText}`}</text>
        </box>
        {entry.argsSummary ? (
          <text fg={TUI_COLORS.muted} wrapMode={expanded ? "word" : "none"} onMouseUp={toggle}>
            {`  args: ${expanded ? entry.argsSummary : truncateText(entry.argsSummary, 100)}`}
          </text>
        ) : null}
        {entry.error ? (
          <text fg={TUI_COLORS.red} wrapMode="word">{`  error: ${entry.error}`}</text>
        ) : null}
      </box>
    )
  }

  if (entry.kind === "compact") {
    return (
      <box paddingLeft={2} paddingRight={1} marginBottom={1} flexShrink={0}>
        <text fg={TUI_COLORS.purple} wrapMode="word">{`✓ ${entry.summary}`}</text>
      </box>
    )
  }

  if (entry.kind === "system") {
    const color =
      entry.tone === "error"
        ? TUI_COLORS.red
        : entry.tone === "success"
          ? TUI_COLORS.green
          : entry.tone === "warn"
            ? TUI_COLORS.amber
            : TUI_COLORS.dim
    return (
      <box paddingLeft={2} paddingRight={1} marginBottom={1} flexShrink={0}>
        <text fg={color} wrapMode="word">{`* ${entry.text}`}</text>
      </box>
    )
  }

  if (entry.kind === "assistant") {
    return (
      <box flexDirection="row" marginBottom={1} flexShrink={0}>
        <text fg={TUI_COLORS.fgBright} width={2} flexShrink={0}>
          {"● "}
        </text>
        <box flexGrow={1} minWidth={0}>
          <markdown
            content={entry.text}
            syntaxStyle={syntaxStyle}
            fg={TUI_COLORS.fg}
            streaming={live}
            tableOptions={MARKDOWN_TABLE_OPTIONS}
          />
        </box>
      </box>
    )
  }

  return null
})
