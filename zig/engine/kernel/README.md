# zig/engine/kernel

## Overview
Manages the Python Programmatic Tool Calling (PTC) execution kernel lifecycle, NDJSON stdio transport, `dill` state snapshotting/revival, unified diff generation, process-group–safe shell execution, and the host tool dispatcher exposed to Python code.

## Interface
- `[bridge.zig:PtcBridge]`: Per-session kernel manager (`init`, `deinit`, `isAlive`, `ensureStarted`, `stop`, `stopDiscard`, `interrupt`, `exec`, `isDirty`, `waitSnapshot`, `scheduleSnapshot`, `snapshotNow`, `inspectVars`, `stderrTailDup`).
- `[bridge.zig:failedResult]` & `[bridge.zig:handleLine]`: Synthetic `exec_result` error builder and bidirectional NDJSON kernel protocol (`exec`, `inspect_vars`, `snapshot_state`, `restore_state`, `interrupt`, `shutdown`, `host_result` outbound; `ready`, `stream`, `vars_snapshot`, `exec_result`, `snapshot_result`, `restore_result`, `host_cancel`, `host_call` inbound).
- `[../../core/diff.zig:unifiedDiff]`: Single-hunk unified diff generator between `old_text` and `new_text`.
- `[../../core/process.zig:CancelToken]`, `[../../core/process.zig:killGroup]`, `[../../core/process.zig:StreamKind]`, `[../../core/process.zig:OutputCallback]`, `[../../core/process.zig:RunOptions]`, `[../../core/process.zig:RunResult]`, & `[../../core/process.zig:run]`: Process-group subprocess runner with deadlines, bounded per-stream output, streaming callbacks, and cancellation.
- `[tools.zig:Outcome]`, `[tools.zig:dispatch]`, & `[tools.zig:globMatch]`: Host tool dispatcher (`fs.read`, `fs.list`, `fs.exists`, `fs.write`, `edit.create`, `edit.replace`, `search.glob`, `search.rg`, `sh.run`, `sh.bg`, `sh.bg_status`, `rlm.*`, `skills.*`, `mcp.*`, `harness.instructions_for`, `harness.read_memory`) and path glob matcher.

## Invariants
- `[bridge.zig:PtcBridge]` & `[bridge.zig:deinit]`: `start_mutex` serializes start/stop/reap, `write_mutex` serializes stdin writes, and `state_mutex`/`state_cond` guard lifecycle flags and queues; callers must call `stop()` or `stopDiscard()` before `deinit()`.
- `[bridge.zig:ensureStarted]`, `[bridge.zig:reapLocked]`, & `[bridge.zig:applyProfile]`: Refuses start during runtime shutdown (`error.ShuttingDown`), kills the worker process group before joining stdout/stderr readers and reaping, restarts the kernel if the policy sandbox profile changes, and restricts snapshot revive/flush to root sessions (`session.parent == null`).
- `[bridge.zig:revive]`, `[bridge.zig:handleDillMissing]`, & `[bridge.zig:snapshotNowTimeout]`: Abandons restore after `MAX_REVIVE_FAILURES` (`2`) for one snapshot, clears the count on a new snapshot or a rewind, permanently latches `snapshot_disabled` if `dill` is missing, enforces `256 MiB` total / `16 MiB` per-variable snapshot caps and `300s` (`10s` on shutdown) timeouts, and runs at most one background snapshot at a time.
- `[bridge.zig:exec]`, `[bridge.zig:startHostCall]`, & `[bridge.zig:handleStderr]`: Always marks `dirty = true`, returns `failedResult` instead of propagating kernel-crash errors, caps concurrent `host_call` tasks at `16`, and caps `stderr_tail` (`8 KiB`) and `child_output` (`16 KiB`).
- `[../../core/diff.zig:unifiedDiff]`: Emits header-only output when line slices match; otherwise emits one hunk with up to `3` context lines per side.
- `[../../core/process.zig:CancelToken]`, `[../../core/process.zig:killGroup]`, & `[../../core/process.zig:run]`: `attach()` re-checks cancellation after publishing `pgid`; `killGroup` only signals `pgid > 1`; `run()` spawns with `pgid = 0`, caps kept/streamed output per stream while still draining pipes, and bounds post-kill pipe reads to `2000 ms`.
- `[tools.zig:dispatch]`, `[tools.zig:Ctx.gate]`, `[tools.zig:writeFile]`, `[tools.zig:editReplace]`, & `[tools.zig:mcpCall]`: Converts `error.Interrupted` to `"Interrupted by user"`, aborts if `token.isCancelled()` triggers before or during approval, enforces `4 MiB` read caps and `changedSince` race checks before atomic file writes, clamps `sh.run` timeouts to `1..1800`s, enforces `s.depth < s.maxDepth()` on recursive spawns/forked skills, and brackets MCP calls with `mcp.call_start`/`mcp.call_end`.

## Side Effects
- `[bridge.zig:ensureStarted]`, `[bridge.zig:sendRawLine]`, `[bridge.zig:interrupt]`, & `[bridge.zig:stopInner]`: Create `artifact_dir`, spawn/reap `python3` in its own process group (optionally via `sandbox.wrap`), exchange NDJSON over stdio pipes, spawn reader/snapshot/`hostCallThread` tasks, send `SIGINT`, and kill process groups via `shell.killGroup`.
- `[bridge.zig:exec]`: Dispatches host tools through `tools.dispatch` and emits `ptc.*`, `host.call`, and `system.notice` events.
- `[../../core/process.zig:run]` & `[../../core/process.zig:killGroup]`: Spawn OS subprocesses, stream output callbacks, and send `SIGKILL` to `-pgid`.
- `[tools.zig:dispatch]`: Reads/walks/atomically writes host files, spawns `rg`/`grep`/`/bin/sh` or background shells, creates/collects/signals RLM subagents, scans/invokes skills, queries/calls external MCP servers, and emits `factory.report`/`mcp.call_*` session events.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
