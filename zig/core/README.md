# zig/core

## Overview
The daemon, engine and native clients share wire types and local I/O primitives through this directory.

- [protocol](protocol/README.md) defines the NDJSON commands, events, envelope and decoding rules.
- [process](process.zig) runs bounded child processes with cancellation, a deadline and process-group cleanup. [tasks](tasks.zig) tracks supervised background work through shutdown.
- [git](git.zig), [worktree](worktree.zig), [workspace files](workspace_files.zig) and [diff](diff.zig) handle repository operations.
- [fs](fs.zig), [sse](sse.zig) and [text](text.zig) provide shared file operations, streamed event decoding and text utilities.

The thread tracker has the following lifecycle.

## Interface
- `[tasks.zig:TaskGroup]`: Thread-tracking struct holding `io`, `mutex`, `cond`, `active`, and `closed`.
- `[tasks.zig:TaskGroup.init]`: Initializes a `TaskGroup` bound to a `std.Io`.
- `[tasks.zig:TaskGroup.spawn]`: Spawns `func(args...)` on a tracked detached OS thread; returns `error.ShuttingDown` if `closed` is `true` or propagates `std.Thread.spawn` errors.
- `[tasks.zig:TaskGroup.close]`: Sets `closed = true` to reject future `spawn` calls.
- `[tasks.zig:TaskGroup.wait]`: Blocks until `active == 0`.

## Invariants
- `[tasks.zig:TaskGroup.spawn]`: Checks `closed` and increments `active` under `mutex` (`lockUncancelable`); registers `errdefer self.done()` so failed thread creation decrements `active` and wakes waiters if `active` reaches `0`.
- `[tasks.zig:TaskGroup.done]`: Executed via `defer` in the spawned thread wrapper; decrements `active` under `mutex` and calls `cond.broadcast(self.io)` when `active == 0`.
- `[tasks.zig:TaskGroup.wait]`: Loops `while (self.active > 0)` under `mutex` using `cond.waitUncancelable` to guard against spurious wakeups.
- `[tasks.zig:TaskGroup]`: `close()` only transitions `closed` from `false` to `true`, and `wait()` does not close the group; callers must call `close()` then `wait()` so `TaskGroup` and argument-referenced state outlive all detached threads.

## Side Effects
- `[tasks.zig:TaskGroup.spawn]`: Creates and detaches OS threads via `std.Thread.spawn` and `th.detach()`.
- `[tasks.zig:TaskGroup.wait]`: Blocks the calling thread on `cond.waitUncancelable` until `active == 0`.
- `[tasks.zig:TaskGroup]`: Mutates shared `active`, `closed`, `mutex`, and `cond` synchronization state across threads.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
