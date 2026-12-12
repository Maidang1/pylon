# zig/engine/agent/rlm

## Overview
Coordinates recursive language model (RLM) subagent trees, factory-context workers, forked skill execution, background shell tasks, inter-agent messaging, and journal-backed descendant tree reconstruction.

## Interface
- `[scheduler.zig:TaskStatus]` & `[scheduler.zig:TaskKind]`: Task lifecycle enum (`queued`, `running`, `done`, `killed`, `failed`) and kind enum (`subagent`, `shell`).
- `[scheduler.zig:Task]`: Handle for a subagent or background shell task (`id`, `owner`, `kind`, `name`, `cmd`, `background`, `status`, `terminal`, `followups`, `factory_context`, `factory_outputs`, `started_ms`, `finished_ms`, `result`, `child`, `pgid`, `log_path`).
- `[scheduler.zig:RlmScheduler]`: Central coordinator providing `init`, `deinit`, `notify`, `childSession`, `agents`, `send`, `readInbox`, `factoryContext`, `factoryEmit`, `factoryOutputs`, `collect`, `spawnSubagent`, `spawnWithContext`, `spawnSkillFork`, `gather`, `wait`, `spawnShell`, `killTask`, `hasActive`, `killTree`, `killAll`, `statusJson`, `tasksJson`, `publishActivity`, `sendTree`, and `broadcastTree`.
- `[history.zig:max_activity_lines]` & `[history.zig:resultPreview]`: `200`-line activity cap and `2000`-byte UTF-8 result preview helper.
- `[history.zig:TreeNode]`, `[history.zig:loadNodes]`, & `[history.zig:legacyNodes]`: Descendant node representation and journal reconstruction helpers.

## Invariants
- `[scheduler.zig:MAX_PARALLEL_SUBAGENTS]` & `[scheduler.zig:RlmScheduler.lock]`: Limits execution to four slots. A parent blocked in `wait` or `gather` yields its slot to queued work and reacquires it before resuming. The `mutex` guards scheduler state (`tasks`, `inbox`, `next_seq`, `running_subagents`, `activity_lines`, `archived_nodes_json`), while `publishActivity` and `sendTree` deliver under lock to keep snapshots ordered with live events.
- `[scheduler.zig:RlmScheduler.loadHistoryLocked]`: Loads archived descendant nodes once per `root` (`archived_nodes_json == null`) before allocating task IDs or emitting tree snapshots, advancing `next_seq` past existing `rlm-<n>` IDs.
- `[scheduler.zig:RlmScheduler.relationship]`: Resolves handles relative to the caller's tree (`parent`, `child`, `sibling`); root sessions cannot address agents in other session trees.
- `[scheduler.zig:RlmScheduler.send]`: Rejects whitespace-only messages (`error.EmptyMessage`), cancelled callers (`error.Interrupted`), and `.killed`/`.failed` targets (`error.TaskClosed`); wakes `.done` targets by resetting `.queued` (`terminal = 0`) and respawning `runSubagent`.
- `[scheduler.zig:RlmScheduler.runSubagent]` & `[scheduler.zig:RlmScheduler.completeLocked]`: Claims `child.tryBegin()` under lock, stops `child.kernel.stop()` after each turn, drains `followups` FIFO while `.running` and uncancelled, always calls `child.end()`, lets `.killed` override completion status, sets `terminal = 1` with `futexWake`, and records `rlm.task_state`.
- `[scheduler.zig:RlmScheduler.collect]`, `[scheduler.zig:RlmScheduler.spawnWithContext]`, `[scheduler.zig:RlmScheduler.factoryEmit]`, `[scheduler.zig:RlmScheduler.gather]`, & `[scheduler.zig:RlmScheduler.logTail]`: `collect` requires `timeout_ms >= 0` and polls in <=25 ms futex slices; `spawnWithContext` requires an object `factory_context`; `factoryEmit` requires an active factory child; `gather` spawns all tasks upfront and awaits sequentially; `logTail` caps reads at 16 MiB and returns the trailing `4096` bytes.
- `[history.zig:descendants]`, `[history.zig:Scan.fold]`, `[history.zig:Row.less]`, & `[history.zig:legacyNodes]`: Validates `frames.isValidSessionId` and matching header `id`/`parent_id` (`error.InvalidChildJournal`), coerces archived `queued`/`running` nodes to `killed`, replays only the active branch (`j.pathSet`) with `rlm.task_state` taking precedence, and sorts ascending by `(created_at_ms, id)`.

## Side Effects
- `[scheduler.zig:RlmScheduler.spawnWithContext]` & `[scheduler.zig:RlmScheduler.spawnSkillFork]`: Create child sessions (`rt.sessions.createChild`), spawn `runSubagent` threads on `rt.tasks`, execute `loop.runTurnBody` and `child.kernel.stop()`, and persist `rlm.task_state`.
- `[scheduler.zig:RlmScheduler.spawnShell]` & `[scheduler.zig:RlmScheduler.logTail]`: Create `{artifact_dir}/{t.id}.log`, spawn OS subprocesses with `pgid = 0` redirected to the log file, spawn `waitShell`, and read log files from disk.
- `[scheduler.zig:RlmScheduler.killTask]`, `[scheduler.zig:RlmScheduler.killAll]`, & `[scheduler.zig:RlmScheduler.spawnShell]`: Signal process groups via `shell.killGroup(pgid)` and interrupt active child sessions (`c.interrupt()`).
- `[scheduler.zig:RlmScheduler.send]`, `[scheduler.zig:RlmScheduler.completeLocked]`, `[scheduler.zig:RlmScheduler.publishActivity]`, & `[scheduler.zig:RlmScheduler.broadcastTree]`: Queue parent notices and emit protocol/journal events (`rlm.task_state`, `bg.task_done`, `bg.task_update`, `rlm.child_event`, `rlm.tree_update`).
- `[history.zig:descendants]`, `[history.zig:readIndex]`, & `[scheduler.zig:RlmScheduler.loadHistoryLocked]`: Open and scan `{home_dir}/session-artifacts/{parent}/rlm` `.jsonl` files and cache serialized archived nodes on `root.archived_nodes_json`.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
