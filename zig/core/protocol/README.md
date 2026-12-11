# zig/core/protocol

## Overview
The daemon, CLI and TUI exchange one JSON object per line over a Unix socket. The integer `version` is the major wire version. New frames use version 1. Readers treat an absent version as v1 and reject unsupported explicit versions before dispatch. Optional feature support is advertised by `workspace.selected`.

## Schema

- [commands.zig](commands.zig) and [events.zig](events.zig) define the tagged unions. Each tag is the literal wire `type` and carries its own payload. [wire.zig](wire.zig) decodes and encodes these types.
- Commands usually place arguments in `payload`. The daemon also accepts legacy top-level arguments and the historical empty tuple for empty requests. An unknown command produces an error. Readers ignore additive object fields and can skip unknown event types.
- Event envelopes include `session_id` and `seq`. Direct replies have sequence zero. Live and replayed session events use the same envelope and payload decoder. The journal uses its own entry metadata and stores the event name alongside its payload. [trace_entry.zig](trace_entry.zig)
- Payloads use typed fields for structured data, including session snapshots, task state, model catalogs, tool results, and span IDs. JSON Schema documents, user-defined factory output ports and opaque values from older Python workers carry arbitrary JSON.
- An omitted goal gate leaves the setting alone on resume. An explicit JSON null clears it. An omitted undo target selects the latest turn. A supplied undo target must be a positive integer.

```json
{"type":"rpc.flush","version":1,"payload":{"request_id":"done"}}
{"type":"rpc.flushed","version":1,"session_id":null,"seq":0,"payload":{"request_id":"done"}}
```

## Interface
- `[frames.zig:PermissionMode]`: Enum (`plan`, `ask`, `auto_edit`, `auto`, `full_access`) with `toString` and `fromString`.
- `[frames.zig:ApprovalDecision]`: Enum (`allow`, `always`, `reject`) with `fromString`.
- `[frames.zig:writeJsonString]`: Writes a quoted, JSON-escaped UTF-8 string to `*std.Io.Writer`.
- `[frames.zig:formatEnvelope]`: Formats an NDJSON envelope (`{"type":...,"version":1,"session_id":...,"seq":...,"payload":...}`) returning a caller-owned slice.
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
