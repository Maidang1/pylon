/** @jsxImportSource @opentui/react */
import type { SyntaxStyle } from "@opentui/core"
import type { TimelineEntry } from "../client/protocol"
import { TUI_COLORS } from "./theme"

export interface TimelineProps {
  entries: TimelineEntry[]
  collapsedPtc: boolean
  thinkingExpanded: boolean
  syntaxStyle: SyntaxStyle
}

export function Timeline({ entries, collapsedPtc, thinkingExpanded, syntaxStyle }: TimelineProps) {
  return (
    <scrollbox flexGrow={1} minHeight={0} stickyScroll stickyStart="bottom" paddingLeft={1} paddingRight={1} paddingTop={1}>
      {entries.length === 0 ? (
        <text fg={TUI_COLORS.dim}>
          Ready. Ask a question, run PTC Python directly with `!code` (e.g. `!x = 42; print(x)`), or type `/` for commands.
        </text>
      ) : null}
      {entries.map((entry) => {
        if (entry.kind === "user") {
          return (
            <box key={entry.id} paddingLeft={1} paddingRight={1} marginBottom={1} flexShrink={0}>
              <text fg={TUI_COLORS.accent} wrapMode="word">{`> ${entry.text}`}</text>
            </box>
          )
        }

        if (entry.kind === "thinking") {
          const preview = entry.text.split("\n")[0] ?? entry.text
          return (
            <box key={entry.id} paddingLeft={1} marginBottom={1} flexShrink={0}>
              <text fg={TUI_COLORS.dim}>
                {thinkingExpanded ? `▾ Thinking [Ctrl+T]` : `▸ Thinking: ${preview.slice(0, 72)} [Ctrl+T]`}
              </text>
              {thinkingExpanded ? <markdown content={entry.text} syntaxStyle={syntaxStyle} fg={TUI_COLORS.dim} /> : null}
            </box>
          )
        }

        if (entry.kind === "compact") {
          return (
            <box key={entry.id} paddingLeft={1} marginBottom={1} flexShrink={0}>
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
            <box key={entry.id} paddingLeft={1} marginBottom={1} flexShrink={0}>
              <text fg={color} wrapMode="word">{`* ${entry.text}`}</text>
            </box>
          )
        }

        if (entry.kind === "assistant") {
          return (
            <box key={entry.id} paddingLeft={1} marginBottom={1} flexShrink={0}>
              <markdown content={entry.text} syntaxStyle={syntaxStyle} />
            </box>
          )
        }

        // PTC Python REPL cell
        const isErr = entry.ok === false || entry.error.length > 0
        const borderColor = isErr ? TUI_COLORS.red : TUI_COLORS.border
        const title = isErr
          ? `✕ python_repl · ${entry.execId} (Traceback · vars preserved)`
          : `● python_repl · ${entry.execId} (${entry.durationMs}ms)`

        return (
          <box
            key={entry.id}
            border
            borderStyle="rounded"
            borderColor={borderColor}
            title={title}
            bottomTitle={collapsedPtc ? "[Ctrl+O expand]" : "[Ctrl+O fold]"}
            bottomTitleAlignment="right"
            paddingLeft={1}
            paddingRight={1}
            marginBottom={1}
            flexShrink={0}
          >
            {collapsedPtc ? (
              <text fg={TUI_COLORS.dim}>
                {`... ${entry.code.split("\n").length} lines hidden (vars preserved in py3.12) ...`}
              </text>
            ) : (
              <box flexDirection="column">
                <code
                  content={entry.code}
                  filetype="python"
                  syntaxStyle={syntaxStyle}
                  streaming={entry.ok === null}
                />
                {entry.stdout.length > 0 ? (
                  <box marginTop={1} paddingTop={0}>
                    <text fg={entry.truncated ? TUI_COLORS.amber : TUI_COLORS.green}>
                      {entry.truncated ? "└─ stdout [bounded 16KB]" : "└─ stdout"}
                    </text>
                    <text fg={TUI_COLORS.dim} wrapMode="word">
                      {entry.stdout}
                    </text>
                  </box>
                ) : null}
                {entry.error.length > 0 ? (
                  <box marginTop={1}>
                    <text fg={TUI_COLORS.red} wrapMode="word">
                      {entry.error}
                    </text>
                  </box>
                ) : null}
              </box>
            )}
          </box>
        )
      })}
    </scrollbox>
  )
}
