# zig/engine/policy/sandbox

## Overview
Detects platform process-sandboxing backends (`bwrap` on Linux, `sandbox-exec` Seatbelt on macOS) and wraps command argument vectors with network-disabled, filesystem-restricted execution profiles derived from `PermissionMode`.

## Interface
- `[sandbox.zig:Profile]`: Enum (`none`, `read_only`, `workspace_write`) with `forMode` (`.plan` -> `.read_only`, `.ask`/`.auto_edit`/`.auto` -> `.workspace_write`, `.full_access` -> `.none`) and `toString`.
- `[sandbox.zig:Backend]`: Enum (`bwrap`, `seatbelt`, `unavailable`) with `toString`.
- `[sandbox.zig:Spec]`: Configuration struct (`profile`, `workspace`, `extra_writable`).
- `[sandbox.zig:detect]`: Probes platform sandbox support and returns `Backend`.
- `[sandbox.zig:wrap]`: Arena-allocates a wrapped command `[]const []const u8` prefixed with `bwrap` or `/usr/bin/sandbox-exec -p <sbpl>` blocking network access and restricting writes per `Spec`.

## Invariants
- `[sandbox.zig:wrap]`: Requires `spec.profile != .none` (`std.debug.assert`) and `backend != .unavailable` (`unreachable` otherwise); allocates all generated strings and slices in the caller-supplied `arena`.
- `[sandbox.zig:Spec]`: `extra_writable`, when non-null, must already exist on disk.
- `[sandbox.zig:wrap]` & `[sandbox.zig:realOrSelf]`: Canonicalizes `spec.workspace` and `spec.extra_writable` via `realPathFileAbsoluteAlloc` (falling back to a duplicated original string) so symlinks such as `/tmp` -> `/private/tmp` align with OS sandbox rules.
- `[sandbox.zig:wrap]`: Enforces mount/rule precedence (`bwrap` later-mount-wins `--ro-bind / /` with `.workspace_write` bind + `.git` read-only overlay when `<ws>/.git` exists; Seatbelt last-rule-wins `(deny network*)`, `(deny file-write*)`, `/dev` & `/private/tmp` & `/private/var/folders` allows, workspace allow/deny with `.git` write denial); `[sandbox.zig:sbplRule]` escapes `"` and `\` in SBPL subpaths.
- `[sandbox.zig:detect]`: Probes `.workspace_write` on `/tmp` (`cwd = "/"`, `timeout_ms = 10_000`) and returns `.unavailable` on any `wrap` error, `shell.run` error, or non-zero exit code.

## Side Effects
- `[sandbox.zig:detect]`: Spawns a probe subprocess (`bwrap ... true` or `/usr/bin/sandbox-exec ... /usr/bin/true`) via `shell.run` and logs warnings via `std.log.warn` on probe failure.
- `[sandbox.zig:wrap]` & `[sandbox.zig:realOrSelf]`: Stats `<workspace>/.git` (`std.Io.Dir.cwd().statFile`) and resolves canonical paths (`realPathFileAbsoluteAlloc`).

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
