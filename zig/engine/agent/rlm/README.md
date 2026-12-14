# zig/engine/agent/rlm

## Overview
Coordinates recursive language model (RLM) subagent trees, factory-context workers, forked skill execution, background shell tasks, inter-agent messaging, and journal-backed descendant tree reconstruction.

## Interface
- `[scheduler.zig:TaskStatus]` & `[scheduler.zig:TaskKind]`: Task lifecycle enum (`queued`, `running`, `done`, `killed`, `failed`) and kind enum (`subagent`, `shell`).
- `[scheduler.zig:Task]` tracks the owner, kind, work description, status, slot and write scope, follow-ups, verification evidence, result and lifetime of a subagent or shell task.
- `[scheduler.zig:RlmScheduler]` manages the live tree, admission, messaging, Factory ports, cancellation and result collection. The Python SDK implements `spawn_many` with bounded concurrent calls to `rlm.spawn`.
- `[board.zig:call]` handles posts, leases and votes. `[board.zig:snapshot]` serves the read-only client view. `[inbox.zig:deliver]` and `[inbox.zig:call]` manage unread messages for a root.
- `[history.zig:max_activity_lines]` & `[history.zig:resultPreview]`: `200`-line activity cap and `2000`-byte UTF-8 result preview helper.
- `[history.zig:TreeNode]`, `[history.zig:loadNodes]`, & `[history.zig:legacyNodes]`: Descendant node representation and journal reconstruction helpers.

## Invariants
- `[scheduler.zig:MAX_PARALLEL_SUBAGENTS]` limits execution to four slots. A parent blocked in `wait`, `gather` or `collect` yields its slot to queued work and reacquires it before resuming. The scheduler mutex guards task state, sequence numbers, slot counts, activity and archived nodes. The root's inbox and board use separate locks.
- `[scheduler.zig:RlmScheduler.loadHistoryLocked]`: Loads archived descendant nodes once per `root` (`archived_nodes_json == null`) before allocating task IDs or emitting tree snapshots, advancing `next_seq` past existing `rlm-<n>` IDs.
- `[scheduler.zig:RlmScheduler.relationship]`: Resolves handles relative to the caller's tree (`parent`, `child`, `sibling`); root sessions cannot address agents in other session trees.
- `[scheduler.zig:RlmScheduler.send]` rejects empty messages, interrupted callers and closed targets. It requeues a completed child for a follow-up. Messages to the root go to its durable inbox.
- `[scheduler.zig:RlmScheduler.runSubagent]` drains follow-ups in order and stops the child kernel between turns. `completeLocked` preserves an earlier kill, records the finish time, advances `terminal_seq` and wakes collectors.
- `[scheduler.zig:RlmScheduler.collect]` accepts nonnegative timeouts. A zero timeout returns immediately. A positive timeout waits on `terminal_seq` in slices of up to 25 ms for cancellation checks. `wait_any` stops on the first settled child. Every snapshot includes the full selection in order, with elapsed time and reported token usage.
- `spawnWithContext` requires an object for `factory_context`. `factoryEmit` requires an active Factory child. `gather` starts the batch up front and waits in order. `logTail` caps reads at 16 MiB and returns the last 4096 bytes.
- `[history.zig:descendants]`, `[history.zig:Scan.fold]`, `[history.zig:Row.less]`, & `[history.zig:legacyNodes]`: Validates `frames.isValidSessionId` and matching header `id`/`parent_id` (`error.InvalidChildJournal`), coerces archived `queued`/`running` nodes to `killed`, replays only the active branch (`j.pathSet`) with `rlm.task_state` taking precedence, and sorts ascending by `(created_at_ms, id)`.

## Side Effects
- The root owns `swarm-board.json` and `inbox.json` in its artifact directory. Writers replace each file atomically. See [local workflows](../../../../docs/prime-agent-parity.md) for persistence and delegation boundaries.
- `[scheduler.zig:RlmScheduler.spawnWithContext]` & `[scheduler.zig:RlmScheduler.spawnSkillFork]`: Create child sessions (`rt.sessions.createChild`), spawn `runSubagent` threads on `rt.tasks`, execute `loop.runTurnBody` and `child.kernel.stop()`, and persist `rlm.task_state`.
- `[scheduler.zig:RlmScheduler.spawnShell]` & `[scheduler.zig:RlmScheduler.logTail]`: Create `{artifact_dir}/{t.id}.log`, spawn OS subprocesses with `pgid = 0` redirected to the log file, spawn `waitShell`, and read log files from disk.
- `[scheduler.zig:RlmScheduler.killTask]`, `[scheduler.zig:RlmScheduler.killAll]`, & `[scheduler.zig:RlmScheduler.spawnShell]`: Signal process groups via `shell.killGroup(pgid)` and interrupt active child sessions (`c.interrupt()`).
- `[scheduler.zig:RlmScheduler.send]`, `[scheduler.zig:RlmScheduler.completeLocked]`, `[scheduler.zig:RlmScheduler.publishActivity]`, & `[scheduler.zig:RlmScheduler.broadcastTree]`: Queue parent notices and emit protocol/journal events (`rlm.task_state`, `bg.task_done`, `bg.task_update`, `rlm.child_event`, `rlm.tree_update`).
- `[history.zig:descendants]`, `[history.zig:readIndex]`, & `[scheduler.zig:RlmScheduler.loadHistoryLocked]`: Open and scan `{home_dir}/session-artifacts/{parent}/rlm` `.jsonl` files and cache serialized archived nodes on `root.archived_nodes_json`.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
