# OpenAI Chat Completions

Select `chat_completions` for a model server that accepts streaming requests at `/chat/completions`. Set the API base URL to the prefix before that path. A local gateway listening on port 8000 might use `http://127.0.0.1:8000/v1`.

```sh
export OPENAI_BASE_URL=http://127.0.0.1:8000/v1
pylon-agent --provider chat_completions --model local-chat exec --ephemeral "Describe this directory"
```

Set `OPENAI_API_KEY` in your environment to a credential accepted by the gateway and replace `local-chat` with its model ID. Keep credentials outside the working tree. The daemon sends a bearer token to the configured endpoint. To use this protocol for future sessions, set `provider` to `chat_completions` in the user's `config.json` along with `base_url`, `model` and the matching credential. A CLI override applies to the selected session.

## Tools and images

The request starts with system instructions and uses Chat `messages`. User text and images become `text` and `image_url` content parts. A model must support images to process them. The daemon requests `stream_options.include_usage` and advertises local functions under `tools[].function`. A non-default thinking level becomes `reasoning_effort` and an explicit service tier becomes `service_tier`.

One assistant turn can contain text and multiple tool calls. The adapter joins interleaved argument fragments by call index or ID. The kernel runs each accepted call through Pylon's existing tool pipeline. Calls in the same Python session share interpreter state and execute in order. Each output uses its own `tool_call_id`. A `display.image(...)` result goes into a user message after **all** outputs of the group, so an image never breaks the pairing of parallel calls.

After a restart the adapter reconstructs these messages from Pylon's portable journal. It skips opaque records belonging to other providers. Imported call IDs with a `|` suffix use the normalized call portion on both sides. A missing historical result is labeled `No result provided`, and an orphan output is omitted. Replaying history never executes the old call again.

## Structured answers

Use a JSON Schema file with a model that supports Chat structured output.

```sh
pylon-agent --provider chat_completions --model local-chat exec \
  --output-schema answer.schema.json "Report whether the examples pass"
```

For example, `answer.schema.json` can contain the following schema.

```json
{
  "type": "object",
  "properties": { "passed": { "type": "boolean" } },
  "required": ["passed"],
  "additionalProperties": false
}
```

The daemon passes this schema to `response_format.json_schema` with `name="result"` and `strict=true`. Support for tool calls, structured output and reasoning levels varies by endpoint. The adapter surfaces provider errors. Hosted web search is unavailable through this adapter.

## Streaming, usage and failures

- Text and reasoning stream separately. For a chunk containing several reasoning aliases, Pylon reads the first nonempty value in `reasoning_content`, `reasoning`, `reasoning_text` order. The portable conversation stores the answer and tool exchanges. Provider-specific reasoning signatures are not replayed.
- Pylon reads trailing usage even after a finish reason. It also accepts `choices[0].usage` if the chunk has no top-level usage object. `[DONE]` terminates the stream immediately. A clean EOF after a finish reason also completes the stream. An EOF without either signal discards the response.
- Input tokens include the prompt's cached tokens. Completion tokens already include reasoning. Cache reads and writes are reported separately when known. The adapter handles both folded cache counts and independent counters reported by OpenRouter-compatible gateways. Missing counts stay unknown at the provider boundary.
- A length limit, refusal, content filter, failed stream or malformed event cannot release partial calls to the kernel. Usage reported with a failed completion is preserved for accounting. An interrupted request follows normal cancellation.
- A transient stream error can use the daemon's retry policy until the first tool fragment arrives. This includes numeric status codes embedded in successful HTTP streams. After tool activity, the daemon reports the failure without automatically repeating that request.

## Source and verification

The reference is Prime Agent `35ca7fa` under `crates/pa-ai/src/providers/`. See `openai_completions/params.rs` for request options, `convert.rs` for images and cache accounting, `stream.rs` and `errors.rs` for termination and failures, and `transform_messages.rs` for tool-history repair.

The implementation lives in `zig/engine/llm/chat_completions.zig`. `tests/chat_completions.test.ts` uses a loopback SSE server and a temporary home to exercise the native CLI, daemon and Python worker. It accepts `PYLON_CLI_BINARY`, `PYLON_DAEMON_BIN` and `PYLON_PYTHON_SCRIPT` for isolated builds.
