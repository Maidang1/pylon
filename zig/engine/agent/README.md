# zig/engine/agent

## Overview
Implements the core agent execution engine, turn/model loop, mid-turn steering queue, reasoning-blind safety reviewer, private side-consultation chat, UTC cron scheduler, quality gates, and background long-running goal/schedule orchestration.

## Interface
- `[loop.zig:AUTO_COMPACT_BYTES]`, `[loop.zig:SkillInvokePayload]`, `[loop.zig:TurnOutcome]`, `[loop.zig:LoopWake]`, `[loop.zig:ManagedTurn]`: Core loop thresholds, outcome enums, and managed/self-paced turn state.
- `[loop.zig:runTurnThread]`, `[loop.zig:runShellThread]`, `[loop.zig:runSkillThread]`, `[compaction.zig:compactThread]`, `[review.zig:reviewThread]`, `[loop.zig:refineThread]`: Thread entry points for prompt turns, `!` shell execution, `/skill` invocations, manual compaction, isolated patch review, and `/refine` proposals.
- `[loop.zig:runTurnBody]`, `[loop.zig:runShellBody]`, `[loop.zig:runManagedPrompt]`, `[loop.zig:instructions]`: Synchronous turn/shell runners and system instruction builder.
- `[loop.zig:formatShellHistory]`, `[loop.zig:renderExecResult]`, `[loop.zig:imageMessageItem]`, `[model_io.zig:messageItem]`, `[loop.zig:defaultShellBin]`: History/image formatting and shell helpers.
- `[loop.zig:executeCall]` & `[loop.zig:modelStep]`: Exposes the `python_repl` model tool and streams protocol events (`user.message`, `turn.finished`, `turn.outcome`, `shell.*`, `skill.loaded`, `llm.*`, `tool.skipped`, `system.notice`, `error`, `consult.answer`, `harness.refine_proposal`).
- `[steering.zig:Delivery]`, `[steering.zig:Queue]`, `[steering.zig:Stop]`, `[steering.zig:receive]`, `[steering.zig:open]`, `[steering.zig:inject]`, `[steering.zig:finish]`, `[steering.zig:stop]`: FIFO mid-turn steering and follow-up prompt queue management.
- `[reviewer.zig:Action]`, `[reviewer.zig:Review]`, `[reviewer.zig:exceedsSizeLimit]`, `[reviewer.zig:review]`: Reasoning-blind LLM safety reviewer for escalated host actions.
- `[consult.zig:Chat]` (`ask`, `cancel`, `clear`, `deinit`): Per-connection private side-question conversation over session history.
- `[cron.zig:Cron]` (`parse`, `nextAfter`): 5-field UTC cron parser and next-run timestamp calculator.
- `[long_tasks.zig:Control]`, `[long_tasks.zig:handles]`, `[long_tasks.zig:commandLocked]`, `[long_tasks.zig:interrupt]`, `[long_tasks.zig:restore]`, `[long_tasks.zig:drive]`: Persistent goal/schedule/loop command handler, startup crash recovery, and 200 ms scheduler loop.
- `[quality_gate.zig:Result]`, `[quality_gate.zig:execute]`: Sandboxed shell verification gate runner.

## Invariants
- `[loop.zig:runTurnThread]`: All thread entry points require the caller to already hold `s.tryBegin()`, always release via `defer s.end()`, and prompt/shell/skill entries pair execution with `rewind.beginTurn`/`rewind.endTurn`.
- `[loop.zig:runPrompt]` & `[loop.zig:runSkillBody]`: Direct `!<python>` bypass is restricted to root sessions (`s.parent == null`) when `!literal_text`; `runManagedPrompt` always routes through the model; `/skill` invocations require `disc.findActive`, `sk.valid`, and `sk.visibility.userVisible()`.
- `[loop.zig:modelLoop]` & `[loop.zig:modelStep]`: Auto-compacts at a model-specific token threshold calibrated by provider usage, injects steering between steps and before `.done`, appends all `function_call` items before executing any call so every call has a paired `function_call_output`, rejects non-`python_repl` calls or invalid args, and caps formatted outputs at 24 KiB on UTF-8 boundaries (`utf8Floor`).
- `[compaction.zig:compactHistory]` & `[loop.zig:parseProposals]`: Compaction rejects empty summaries and re-injects only recent valid `modelVisible()` skills (20 KiB each / 60 KiB total); refine proposals validate skill names, `context: fork` on subagent proposals, and skill bodies.
- `[steering.zig:receive]`, `[steering.zig:inject]`, `[steering.zig:finish]`, `[steering.zig:stop]`: Require root sessions for `receive`/`stop`, serialize queue and `s.busy` transitions under `s.mutex`, inject steering only between paired model steps, and downgrade leftover steer items on `finish`.
- `[reviewer.zig:review]`: Rejects actions > 16 KiB (`exceedsSizeLimit`) as `.unavailable`, sends only up to 6 root real user messages (`with_tools = false`) so agent reasoning cannot authorize actions, and requires `"decision"` to be `"allow"` or `"block"`.
- `[consult.zig:Chat.ask]` & `[consult.zig:Question.run]`: Reject empty or concurrent consultations, copy history under `s.mutex`, disable tools, and verify `chat.active == q` before mutating `chat.history`; `Chat.deinit` blocks on `cond` until `workers == 0`.
- `[cron.zig:Cron.parse]` & `[cron.zig:Cron.nextAfter]`: Require 5 fields, apply OR semantics (`either_day`) when both day-of-month and weekday are constrained, and bound search to one 400-year Gregorian cycle (`146097` days + 1).
- `[long_tasks.zig:commandLocked]`, `[long_tasks.zig:tick]`, `[long_tasks.zig:finish]`, `[long_tasks.zig:restoreSession]`: Require root sessions, serialize mutations under `long_tasks.mutex`, enforce UTC timezones and single schedule triggers (`at_ms`/`every_seconds`/`cron`), run at most one worker per session, require `.passed` quality gates before goal completion, and transition any in-flight crashed goal/schedule to `.paused` on startup.
- `[quality_gate.zig:execute]`: Refuses to run unsandboxed if the mode requires a sandbox and `s.rt.sandbox == .unavailable`, returning `.status = .error`.

## Side Effects
- `[loop.zig:modelStep]`, `[reviewer.zig:review]`, & `[consult.zig:Question.complete]`: Perform LLM network I/O via `llm.stream` and update session token usage.
- `[loop.zig:executeCall]` & `[loop.zig:runShellBody]`: Execute Python code in the PTC kernel (`s.kernel.exec`), spawn OS shell subprocesses (`shell.run`), and spawn forked skill subagents (`scheduler.spawnSkillFork`).
- `[loop.zig:runModelLoopBounded]`, `[steering.zig:injectItems]`, & `[steering.zig:finish]`: Mutate session history, notices, skill injections, rewind checkpoints, approvals, and emit protocol/journal events.
- `[long_tasks.zig:save]`, `[long_tasks.zig:load]`, `[long_tasks.zig:restore]`, & `[long_tasks.zig:preparePrompt]`: Read/atomically write `<artifact_dir>/long-tasks.json` (mode `0o600`), scan `<home_dir>/session-artifacts`, and read `loop.md` prompt files.
- `[long_tasks.zig:drive]` & `[long_tasks.zig:tick]`: Poll sessions every 200 ms, spawn background workers via `rt.tasks.spawn`, and invoke `quality_gate.execute` (`shell.run` + `sandbox.wrap`).

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
