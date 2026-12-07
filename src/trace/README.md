# Trace (`src/trace`)

## Overview
Session trace reconstruction, automated problem diagnostics, local HTTP viewer server, and browser UI for inspecting Pylon session journals. `history.ts` reconstructs branch lineages, pairs async execution events, analyzes context/compaction history, and flags turn/cell mistake patterns; `server.ts` exposes a loopback `Bun.serve` API and CLI commands (`trace` / `trace scan`); `viewer.html` and `viewer.js` render the interactive multi-pane trace inspector.

## Interface
- `[src/trace/history.ts:buildTrace]`: Reconstructs branch leaves, normalized timeline `TraceStep[]`, context/compaction metrics, and detected `Problem[]` from raw `TraceEntry[]`.
- `[src/trace/history.ts:findProblems]` and `[src/trace/history.ts:hostCallFailed]`: Scans normalized steps for execution/turn anomalies and classifies failed SDK `host.call` records.
- `[src/trace/history.ts:TraceEntry]`, `[src/trace/history.ts:HostCall]`, `[src/trace/history.ts:TurnOutcome]`, `[src/trace/history.ts:TraceStep]`, `[src/trace/history.ts:Problem]`: Exported TypeScript interfaces for raw journal records, host calls, turn outcomes, normalized steps, and problem diagnostics.
- `[src/trace/server.ts:startTraceViewer]`: Starts a loopback `Bun.serve` HTTP server on `127.0.0.1:0` serving `viewer.html` at `/`, `GET /api/sessions`, and `GET /api/sessions/:id` (with optional `?leaf=`).
- `[src/trace/server.ts:runTraceViewer]` (`--no-open`, `--help`, `-h`) and `[src/trace/server.ts:runTraceScan]` (`--json`, `--help`, `-h`): CLI handlers for launching the trace viewer server or scanning all workspace sessions for problems.
- `[src/trace/viewer.js:loadSessions]`, `[src/trace/viewer.js:loadTrace]`, `[src/trace/viewer.js:showPane]`: Browser module entrypoint and view controllers for fetching `/api/sessions` and `/api/sessions/:id`, updating branch/context/problem/step/detail views, and switching responsive panes.
- `[src/trace/viewer.html:#sessions]`, `[src/trace/viewer.html:#branch]`, `[src/trace/viewer.html:#steps]`: Three-pane HTML document exposing DOM hooks (`#search`, `#session-list`, `#branch`, `#branch-context`, `#problems`, `#steps`, `#detail-content`, `#compaction-nav`, `#announcement`).

## Invariants
- `[src/trace/history.ts:buildTrace]` assumes `entries` arrive in append order (`currentLeaf = entries.at(-1)?.id ?? null`), derives `branches` from unreferenced `id`s (newest-first), throws `RangeError` if `requestedLeaf` is not in `branches`, and throws `Error("Incomplete journal ancestry")` on missing `parent_id` or cycles.
- `[src/trace/history.ts:stepsOnPath]` isolates the single selected branch path before pairing `ptc.exec_*`, `shell.exec_*`, and `mcp.call_*` start/end events by `${tool}/${payload.id}`, attaches `host.call` only to still-pending `python/${payload.exec_id}` cells and `turn.outcome` to active `turn` markers, tracks `!`-prefixed `directPython` as `userInitiated` (resetting on `turn`/`undo`/`redo`/`item`), and sets `nextActionId` only on non-`incomplete` steps within `user`/`turn`/`shell`/`undo`/`redo` boundaries.
- `[src/trace/history.ts:analyzeContext]` sets `sizeSource` to `recorded` (both `before_bytes` and `after_bytes` present), `reconstructed`, or `unavailable`, resets `history` to one `"Previous summary"` entry of `afterBytes` at each compaction, and sets `usage.inputTokens`/`outputTokens` to `null` if no `usage` rows exist or any row omits token counts.
- `[src/trace/history.ts:findProblems]` evaluates per-step (`turn_failed`, `budget_exhausted`, `goal_blocked`, `error`, `rewound`, `interrupted`, `reviewer_blocked`, `not_executed`, `kernel_crash`, `hidden_failure`) and per-turn (`steered`, `same_retry`, `repeated_failure` at count 3, `truncated_unread` unless `_last_overflow_output` appears later, `ended_after_failure`) rules, sorted by severity (`high` < `medium` < `low`) then ascending `stepId`.
- `[src/trace/server.ts:startTraceViewer]` enforces exact `Host` header match (`403`), `GET`-only (`405`), session ID regex `/^\/api\/sessions\/([a-zA-Z0-9_-]{1,64})$/` (`404`), positive safe-integer `?leaf` (`400`), and `Cache-Control: no-store` on all JSON responses.
- `[src/trace/server.ts:query]` opens an unattached `DaemonClient({ restartStale: false })` per request (30s timeout, `seq === 0`), returns `503` if `!client.supportsSessionTrace`, maps daemon `"Unknown session"` to `404` (other daemon errors to `502`), and maps `RangeError` from `buildTrace` to `400`; `[src/trace/server.ts:runTraceScan]` records per-session `{ id, title, error }` entries instead of aborting.
- `[src/trace/viewer.js:loadTrace]` aborts prior in-flight `/api/sessions/:id` fetches via `AbortController`, disables `#branch` when fewer than 2 branches exist, preserves selected step ID across branch switches, constructs all dynamic DOM via `document.createElement` + `.textContent` (never `innerHTML`), and offers a `Load current trace` fallback on HTTP `400` branch errors.
- `[src/trace/viewer.js:openSession]` skips reloading when `session.id === activeSession?.id` and auto-switches to `timeline` when `matchMedia('(max-width: 58rem)')` matches; `[src/trace/viewer.html:#branch]` keeps `#branch` and `.jumps` disabled and metadata panels hidden until populated.

## Side Effects
- `[src/trace/history.ts:buildTrace]` mutates only newly constructed `TraceStep` objects during path and context analysis (pure in-memory, no I/O).
- `[src/trace/server.ts:startTraceViewer]` binds a loopback TCP socket on `127.0.0.1:0`; `[src/trace/server.ts:query]` opens and closes a `DaemonClient` IPC connection per request (`session.list`, `session.trace`).
- `[src/trace/server.ts:runTraceViewer]` writes the viewer URL to stdout and, unless `[src/trace/server.ts:--no-open]` is set, spawns `open` (darwin) or `xdg-open` detached (`unref()`).
- `[src/trace/server.ts:runTraceScan]` queries `DaemonClient` for workspace sessions/traces and prints JSON or formatted diagnostics to stdout.
- `[src/trace/viewer.js:getJson]` and `[src/trace/viewer.js:selectStep]` issue browser `fetch` calls to `/api/sessions` and `/api/sessions/:id`, mutate module-level viewer state, update DOM attributes/focus/scroll, and announce changes to `#announcement`; `[src/trace/viewer.html:#steps]` loads `./viewer.css` and `./viewer.js`, triggering initial session fetch on load.

## Verification
- Run: `bun test && bun run typecheck`
