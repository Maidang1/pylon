# zig/engine/policy

## Overview
Evaluates host-side permission policies (`plan`, `ask`, `auto_edit`, `auto`, `full_access`) for tool effects (`read`, `write`, `exec`, `cell`, `mcp`), remembers session-scoped approvals, tracks consecutive auto-review blocks, and canonically resolves target paths against the workspace and `.git` boundary.

## Interface
- `[policy.zig:Effect]`: Enum of tool effect categories (`read`, `write`, `exec`, `cell`, `mcp`).
- `[policy.zig:Verdict]`: Enum of permission outcomes (`allow`, `ask`, `deny`, `review`).
- `[policy.zig:MAX_REVIEW_BLOCKS]`: Constant (`3`) bounding consecutive `.review` blocks before escalating to `.ask`.
- `[policy.zig:AllowedCommand]` & `[policy.zig:AllowedMcpTool]`: Structs storing remembered `(cwd, command)` and `(server, tool)` approval pairs.
- `[policy.zig:Query]`: Input struct describing a permission check (`effect`, `inside`, `skill_root`, `protected`, `cwd`, `command`, `sandboxed`, `escalate`, `read_only`, `always_allowed`, `mcp_server`, `mcp_tool`).
- `[policy.zig:Policy]`: Mutex-protected permission state with `init`, `deinit`, `getMode`, `setMode`, `check`, `remember`, `rememberMcp`, and `recordReview`.
- `[policy.zig:ResolvedPath]` & `[policy.zig:resolvePath]`: Canonical path resolver returning lexical `full`, symlink-resolved `real`, `inside`, and `protected_git` flags with `deinit`.

## Invariants
- `[policy.zig:Policy]`: All state-accessing methods (`getMode`, `setMode`, `check`, `remember`, `rememberMcp`, `recordReview`) acquire `self.mutex` via `lockUncancelable(self.io)` and release on return; `deinit` frees all owned slices and invalidates `self.*`.
- `[policy.zig:Policy.setMode]`: Changing permission mode resets `review_blocks` to `0`.
- `[policy.zig:Policy.check]`: Enforces mode- and effect-specific verdicts: `full_access` always allows; `.plan` denies `.write`, `.exec`, and non-read-only `.mcp`; `.read` allows when `inside`, `skill_root`, `sandboxed`, or `mode == .auto`; `.write` requires `.auto_edit` (inside and non-protected) or `.auto` (with `escalate` routed to `reviewOrAsk()`); `.exec` and `.cell` allow if `sandboxed`, route to `reviewOrAsk()` in `.auto` (when `escalate` for `.exec`), and otherwise require remembered approvals; `.mcp` allows `read_only` and `always_allowed`, routes to `reviewOrAsk()` in `.auto`, and otherwise requires remembered `(mcp_server, mcp_tool)` pairs.
- `[policy.zig:Policy.reviewOrAsk]` & `[policy.zig:Policy.recordReview]`: Returns `.review` while `review_blocks < MAX_REVIEW_BLOCKS` (`3`), then falls back to `.ask`; `recordReview(true)` resets `review_blocks` to `0`, while `recordReview(false)` saturating-increments it.
- `[policy.zig:Policy.remember]` & `[policy.zig:Policy.rememberMcp]`: No-ops in `.auto` mode; `remember` ignores `.read`, `.write`, and `.mcp` effects, deduplicates `(cwd, command)` for `.exec` or sets `always_cell = true` for `.cell`, and silently returns on allocation failure.
- `[policy.zig:resolvePath]`: Canonicalizes both `workspace` and the deepest existing ancestor via `realPathFileAbsoluteAlloc` so symlinks cannot escape the workspace or bypass `.git` protection (falling back to lexical checks if the workspace does not exist); `isWithin` and `isWithinGit` enforce exact path-segment boundaries.

## Side Effects
- `[policy.zig:resolvePath]`: Performs filesystem `realpath` I/O via `std.Io.Dir.realPathFileAbsoluteAlloc` on `workspace` and target ancestor paths.
- `[policy.zig:Policy.remember]`, `[policy.zig:Policy.rememberMcp]`, `[policy.zig:Policy.deinit]`, & `[policy.zig:ResolvedPath.deinit]`: Allocate and free heap-owned string slices and lists.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
