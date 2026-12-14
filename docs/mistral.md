# Mistral Chat Completions

Pylon uses the `chat_completions` transport. The profile ID `mistral` enables the Mistral dialect on a gateway, including a loopback fixture. The DNS name `mistral.ai` or a subdomain such as `api.mistral.ai` also enables it. The model name alone has no effect on other Chat Completions gateways.

## Setup

Add an entry to `$PYLON_HOME/providers.json` (by default `~/.pylon/providers.json`). Keep existing profiles.

```json
{
  "mistral": {
    "provider": "chat_completions",
    "base_url": "https://api.mistral.ai/v1",
    "model": "mistral-small-latest"
  }
}
```

Pipe a key from your secret manager into `pylon-agent login mistral --api-key-stdin`. This selects the profile. See [provider login](provider-login.md) for local storage and logout.

```sh
pylon-agent auth status mistral
pylon-agent --provider mistral --model mistral-small-latest exec "Summarize the project"
pylon-agent auth use config
```

Use a base ending in `/v1` for both generation and model discovery. The generation path also supports a bare server URL by appending `v1/chat/completions`. The request uses Bearer authorization and SSE. The profile uses the saved URL from login, so log in again after editing it.

## Requests and streaming

The reference is Prime `35ca7fa`, specifically `crates/pa-ai/src/providers/mistral/{mod,convert,stream}.rs`, `providers/transform_messages.rs` and `utils_inner/hash.rs`.

- Mistral generation requests send the current Pylon session ID in `x-affinity` for prefix cache reuse. Tool follow-ups, side questions and compaction use the same ID. Pylon checks the active route on each attempt and omits the header when there is no session ID or the route is outside the Mistral dialect.
- Pylon sends `model`, `messages`, `stream: true` and nonempty function tools with `strict: false`. It omits generic `stream_options`, `parallel_tool_calls` and `service_tier`. An explicit Pylon output schema still uses the Chat JSON schema extension. Native web search is unavailable.
- An explicit thinking level above off maps to `reasoning_effort: "high"` on `mistral-small-2603`, `mistral-small-latest` and `mistral-medium-3.5`. Magistral models use `prompt_mode: "reasoning"`. Default and off omit both fields. Pylon lacks Prime's complete model capability map. Unknown model IDs omit reasoning switches. Codestral models are treated as text-only.
- Text can be a string or an array of strings and typed blocks. Each `thinking` block joins its nested text pieces into one `llm.reasoning_delta`. Text goes to `llm.text_delta` in wire order. The last usage-only chunk counts. Pylon reports input tokens including cache hits and reports cached reads separately.
- Tool deltas accumulate by index in first-seen order. Missing or negative indices use zero. A later ID or name replaces its earlier value. The literal ID `"null"` counts as absent. A missing ID derives from `toolcall:<index>`. JSON objects and string fragments both work. The engine receives complete calls at the end of the attempt. It has no separate partial argument event.
- `length` and `model_length` report truncation. An error stop, SSE error, cancellation or EOF before a finish reason or `[DONE]` discards pending calls. Pylon uses its shared HTTP error and retry handling. A request that has seen a tool delta cannot retry the same attempt.

## Replay

A `pylon_mistral_content` journal item retains the ordered text and thinking blocks and original call IDs. The ordinary assistant text and tool records remain available to other providers. Matching requires the same profile, model and base URL, ignoring trailing slashes. The matching assistant text mirror is skipped once. On a switch, Pylon omits private reasoning and uses only the portable history.

On the original model, service-issued IDs survive unchanged. Imported calls use Prime's ASCII alphanumeric filtering and nine-character normalization. For other lengths, the hash uses UTF-16 code units and two wrapping 32-bit words rendered in base 36. If two IDs collide, Pylon retries with a numbered suffix. The result references the exact ID sent on its call. Orphan outputs are ignored and interrupted calls get an explicit missing-result error.

Tool messages carry the function name, a text block and any inline images with a flat `image_url` string. An explicit error flag adds `[tool error]`. Portable outputs without an error flag keep the original diagnostic text. Empty output and omitted media use placeholders. Replay never executes stored calls.

## Integration and verification

The shared LLM dispatch uses `chat.streamPath(cfg)`, `chat.mistralAffinity(cfg, hooks)`, `chat.readAttemptForConfig(allocator, cfg, body_reader, hooks, cancel, attempt)` and `chat.isNativeHistory(item)`. Other providers must skip this native record, including Google's list of foreign markers.

The Zig tests in `chat_completions.zig` and `mistral.zig` cover routing, hash vectors, missing results, media and mirror matching. `tests/mistral.test.ts` runs a local daemon against a loopback SSE server with temporary credentials, executes real Python tools, restarts and switches models or profiles. These checks do not contact the hosted service.
