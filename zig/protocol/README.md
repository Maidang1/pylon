# zig/protocol

## Overview
Provides shared wire-protocol primitives for the `pylon` Zig daemon, including permission and approval enums, NDJSON envelope formatting, UTF-8–safe JSON string escaping, an incremental flat JSON object builder, and strict session ID / JSON field helpers.

## Interface
- `[frames.zig:PermissionMode]`: Enum (`plan`, `ask`, `auto_edit`, `auto`, `full_access`) with `toString` and `fromString`.
- `[frames.zig:ApprovalDecision]`: Enum (`allow`, `always`, `reject`) with `fromString`.
- `[frames.zig:writeJsonString]`: Writes a quoted, JSON-escaped UTF-8 string to `*std.Io.Writer`.
- `[frames.zig:formatEnvelope]`: Formats an NDJSON envelope (`{"type":...,"session_id":...,"seq":...,"payload":...}`) returning a caller-owned slice.
- `[frames.zig:JsonObject]`: Incremental flat JSON object builder (`init`, `deinit`, `str`, `optStr`, `int`, `boolean`, `raw`, `finish`).
- `[frames.zig:stringifyValue]`: Serializes an arbitrary `std.json.Value` to owned JSON bytes.
- `[frames.zig:isValidSessionId]`: Validates session ID strings for safe directory naming.
- `[frames.zig:getStringField]`, `[frames.zig:getIntField]`, `[frames.zig:getBoolField]`, `[frames.zig:getObjectField]`: Typed accessors over `std.json.ObjectMap`.

## Invariants
- `[frames.zig:PermissionMode.fromString]` and `[frames.zig:ApprovalDecision.fromString]`: Strictly match known tags and return `null` on any unrecognized input.
- `[frames.zig:writeJsonString]`: Validates multi-byte UTF-8 sequences (replacing invalid/truncated bytes with `U+FFFD`) and escapes quotes, backslashes, `\n`, `\r`, `\t`, `\b`, `\f`, and control bytes `< 0x20` (`\uXXXX`).
- `[frames.zig:formatEnvelope]`: Assumes `payload_json` is already valid JSON (written verbatim), emits `"session_id":null` when `session_id` is `null`, omits any trailing newline, and transfers slice ownership to the caller.
- `[frames.zig:JsonObject]`: Requires `init` before writing fields; `raw` writes `json` verbatim without validation; `finish` closes the object and returns a caller-owned slice via `toOwnedSlice()`, while `deinit` frees internal buffers.
- `[frames.zig:isValidSessionId]`: Enforces length `1..=64` containing only ASCII alphanumeric characters, `-`, or `_` to prevent path traversal.
- `[frames.zig:getStringField]`, `[frames.zig:getIntField]`, `[frames.zig:getBoolField]`, `[frames.zig:getObjectField]`: Perform no type coercion and return `null` when the key is missing or has a different JSON value variant.

## Side Effects
- None

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
