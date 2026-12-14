# Google Gemini in Pylon

Use the `google` provider for native Gemini GenerateContent. With a local `GEMINI_API_KEY` set, launch a session with the following command.

```sh
pylon-agent --provider google --model gemini-2.5-flash
```

The provider also accepts `GOOGLE_API_KEY` as a fallback. `GEMINI_BASE_URL` sets the API root, normally `https://generativelanguage.googleapis.com/v1beta`. For a compatible gateway use its API root and a credential intended for that gateway. Keep credentials out of prompts, session exports and terminal history.

## Requests

Pylon posts to `/models/MODEL:streamGenerateContent?alt=sse` under that root. API-key requests use `x-goog-api-key`. The model and streaming mode live in the URL. The body contains `systemInstruction`, `contents` and, when needed, `tools` and `generationConfig`.

- Tools such as `python_repl` use `functionDeclarations` with `parametersJsonSchema`. Each returned `functionCall` is paired with one `functionResponse` in the next user message. Generated local IDs stay local. A provider-supplied ID is preserved when unique.
- JSON output schemas use `responseMimeType` set to `application/json` and `responseJsonSchema`. A search request adds `googleSearch`. Model support for combined tools, search and schemas varies. Rejections are surfaced to the caller.
- The default effort leaves thinking to the endpoint. Explicit efforts use token budgets on Gemini 2.5 and thinking levels on Gemini 3. The lowest budget for 2.5 Pro is 128. On level-based models `none` requests the lowest supported level without visible thoughts.
- [Media attachments](media-attachments.md) use `inlineData`. Gemini 3 receives tool images inside the corresponding function response. For older Gemini models the images follow all tool responses in a user message. Videos follow tool responses as user parts on both generations. This supports inline MP4 and WebM input only. There is no upload service or generated-media output.

A text-only session can also select Gemini for [image turns and compaction](model-routing.md) through user settings.

## Streaming and replay

Only the first candidate is used. A part with `thought: true` goes to the reasoning stream. A signature alone does not change the channel. Signed parts, including empty text, keep their original boundaries. The session stores a `pylon_google_content` item with the requested model, base URL, profile and local call IDs alongside the portable assistant and tool history. Matching requests reuse the original parts exactly once, including after a daemon restart. Switching model, endpoint or profile uses portable history without the signatures.

Input usage includes prompt tokens and tool-use prompt tokens. The prompt count already includes cache reads, which Pylon also reports separately. Output includes candidate and thought tokens. Later metadata updates replace individual counters, preserving an explicit zero and fields that earlier chunks reported.

The adapter waits for a successful `STOP` before releasing tool calls. `MAX_TOKENS` produces the standard truncation error. Blocked prompts, other finish reasons, malformed calls, provider errors and incomplete streams fail the step. Reported usage is still accounted for. A transient failure can retry before any tool activity. Once a call has appeared, retrying the stream could repeat work and is disabled.

## Source and verification

Prime Agent at `35ca7fa` defines requests in `crates/pa-ai/src/providers/google.rs`, conversion in `google_shared.rs` and candidate processing in `google_stream.rs`. Pylon adds native video and rejects partial calls on failed completions. The native tests in `tests/gemini.test.ts` use a loopback SSE endpoint, a temporary daemon home and a real Python kernel.
