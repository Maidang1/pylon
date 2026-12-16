# zig/engine/llm

## Overview
Implements streaming LLM clients and SSE parsing for both the OpenAI Responses API (`/responses`) and the Anthropic Messages API (`/messages`), along with model catalog discovery (`/models`) and thread-safe stream cancellation.

## Interface
- `[responses.zig:Provider]`, `[responses.zig:ServiceTier]`, `[responses.zig:Config]`, `[responses.zig:providerDefaults]`: Provider selection (`responses`, `anthropic`, `chat_completions`, `google`, `bedrock`), service tiers (`auto`, `default`, `flex`, `priority`), configuration, and environment-backed defaults.
- `[responses.zig:Request]`, `[responses.zig:Hooks]`, `[responses.zig:Cancel]`, `[responses.zig:FunctionCall]`, `[responses.zig:TurnResult]`, `[responses.zig:Outcome]`, `[responses.zig:stream]`: Streaming completion API with reasoning/text delta callbacks and thread-safe socket cancellation.
- `[responses.zig:PTC_TOOL_SCHEMA_JSON]`, `[responses.zig:anthropic_version]`, & `[responses.zig:isNativeHistory]`: `python_repl` tool schema, Anthropic API version constant (`"2023-06-01"`), and native-history detection re-export.
- [Codex Responses](../../../docs/codex-responses.md) uses OAuth-backed HTTP events on a named profile. [Mistral](../../../docs/mistral.md) preserves native calls and reasoning in Chat Completions history.
- [Bedrock](../../../docs/bedrock.md) decodes binary ConverseStream frames and uses bearer or regional SigV4 authentication. [Azure and Vertex](../../../docs/azure-vertex.md) extend Responses and Google endpoint handling.
- [Chat Completions](../../../docs/chat-completions.md) maps portable tool records to streamed function calls and tool messages. [Gemini](../../../docs/gemini.md) preserves signed parts on matching requests, with portable records for other endpoints.
- `[anthropic.zig:isNativeHistory]`, `[anthropic.zig:buildPayload]`, & `[anthropic.zig:readStream]`: Anthropic native history predicate (`pylon_anthropic_content`), Messages API payload builder, and SSE stream parser.
- `[models.zig:Endpoint]`, `[models.zig:LevelsByModel]`, `[models.zig:Catalog]`, `[models.zig:list]`, & `[models.zig:message]`: Endpoint selection, `{base_url}/models` catalog fetch with reasoning levels, and human-readable error formatting.
- `[../../core/sse.zig:Event]` & `[../../core/sse.zig:SseReader]`: Incremental Server-Sent Events parser (`init`, `deinit`, `next`).

## Invariants
- `[responses.zig:stream]` & `[responses.zig:Cancel]`: Rejects empty or control-character-containing `api_key` values, uses non-pooled non-redirecting `std.http.Client` requests, caps error bodies at 64 KiB, and serializes socket `fd` binding/cancellation under `Cancel.mutex` so `trigger()`/`bind()` shut down the active socket and map post-trigger I/O errors to `error.Cancelled`.
- `[responses.zig:buildPayload]` & `[responses.zig:Collector]`: Strips `pylon_anthropic_content` items, forces `"stream":true,"store":false`, tracks parallel function calls by `item_id` (dropping empty names), and requires `response.completed` (a `response.incomplete` response or `status:"incomplete"` completed event is rejected as truncated) or `[DONE]` before returning `.ok`.
- `[anthropic.zig:buildPayload]` & `[anthropic.zig:readStream]`: Coalesces adjacent same-role blocks, restricts image blocks to `data:image/...;base64,...`, suppresses portable assistant/tool-call items after `pylon_anthropic_content` within a turn, preserves `tools` with `tool_choice: {"type":"none"}` when `!with_tools` and tool history exists, validates sequential content block lifecycle until `message_stop`, requires object `tool_use` inputs, and sums base + cache-read + cache-creation input tokens.
- `[models.zig:Endpoint.select]` & `[models.zig:list]`: Reuses saved `api_key` only when `draft_key` is empty and `draft_url` matches `config.base_url` (ignoring trailing `/`); validates `http`/`https` URLs without credentials/query/fragment/NUL bytes and caps `curl` output at 4 MiB.
- `[../../core/sse.zig:next]` & `[../../core/sse.zig:parseField]`: Returned `Event.name` and `Event.data` slices alias internal buffers and are invalidated by the next `next()` or `deinit()`; discards empty-data events and flushes trailing events at EOF.

## Side Effects
- `[responses.zig:providerDefaults]`: Reads `ANTHROPIC_BASE_URL`, `ANTHROPIC_API_KEY`, `ANTHROPIC_MODEL`, `OPENAI_BASE_URL`, `OPENAI_API_KEY`, and `OPENAI_MODEL` from the environment map.
- `[responses.zig:stream]` & `[responses.zig:Cancel.trigger]`: Opens HTTP/TLS connections via `std.http.Client`, transmits API keys and prompts, calls `std.c.shutdown(fd, 2)` on cancel, and invokes `hooks.on_text` / `hooks.on_reasoning`.
- `[anthropic.zig:readStream]` & `[../../core/sse.zig:readLine]`: Consumes bytes from `*std.Io.Reader` and invokes `hooks.on_text` / `hooks.on_reasoning`.
- `[models.zig:list]`: Spawns a `curl` subprocess, writes auth headers to stdin, executes `GET {base_url}/models`, and kills/reaps the child process.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
