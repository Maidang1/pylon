# Routing image turns and compaction summaries

A text-only model can handle most turns while a vision model reads screenshots. A separate summarizer can reduce the cost of compaction. Both options can send conversation history to another provider and incur charges. Choose providers that may receive the session's content.

## Configure routes

Edit `$PYLON_HOME/settings.json` (normally `~/.pylon/settings.json`). Pylon also reads these keys from the user `config.json`. The settings file wins for keys present in both files. Pylon ignores project files for these choices.

```json
{
  "imageModel": "google/gemini-2.5-flash",
  "auxiliaryModel": "responses/gpt-4.1-mini",
  "allowedModels": ["google/gemini-2.5-flash", "responses/gpt-4.1-mini"]
}
```

- A selector uses `provider/model-id`. Provider names can be `responses`, `chat_completions`, `anthropic`, `google`, `bedrock` or a saved [login profile](provider-login.md). Slashes after the first belong to the model ID. A bare ID selects a unique match in the user catalog or uses the session provider if the catalog has no match. Ambiguous IDs require a provider.
- `allowedModels` is optional. It checks these two routes against complete selectors and bare IDs using case-insensitive glob patterns. An empty list disables both routes. This check applies to automatically chosen targets. It does not restrict the existing foreground session or act as a global policy for other commands.
- Set `images.blockImages` to `true` to omit image and native video inputs on these model calls. The model sees a short notice. The session journal can still contain the original media.
- Remove both selectors to keep the original behavior. Foreground requests then stay on the session model. Compaction uses the existing session override or configured `subagent_model`, with the session model as its default.

A target on the session provider uses the same credential. A different provider or profile resolves its own credential, including OAuth refresh when enabled. A key supplied for the foreground session stays with its provider. Resolution never changes the selected login or writes to `config.json`. A child with a pinned provider cannot change providers through a route.

## Describe custom models

The native model list supplies IDs and may lack input capabilities. An optional user file at `$PYLON_HOME/models.json` describes private models in Prime's provider format.

```json
{
  "providers": {
    "responses": {
      "models": [
        { "id": "local-text", "input": ["text"] }
      ]
    },
    "research": {
      "models": [
        { "id": "screenshots", "input": ["text", "image"], "reasoning": false },
        { "id": "summary", "input": ["text"], "contextWindow": 64000, "maxTokens": 4096 }
      ]
    }
  }
}
```

With a saved `research` profile, choose `research/screenshots` and `research/summary` in settings. The catalog supplies metadata only. Endpoint and credential fields in this file are ignored. Register the provider separately. Model IDs are matched exactly, ignoring case within the catalog. A `thinkingLevelMap` can declare supported levels. Unsupported efforts move to the nearest higher supported level, then the nearest lower one. A model with `reasoning: false` uses its provider default. Unsupported service tiers are reduced for the routed request.

Catalog input declarations override the built-in family defaults. Recognized vision families include Gemini, current Claude and GPT-4o, GPT-4.1 and GPT-5/6. If a session model has unknown capabilities and you set `imageModel`, Pylon uses that route for images. A configured private target without local capability metadata is passed through to its authenticated provider. Pylon does not query a remote catalog on each turn. A provider rejection remains visible.

## What happens on a turn

1. Attach an image with [the terminal or Python SDK](media-attachments.md). If the session model already accepts images it keeps the turn. Otherwise Pylon checks the configured route before making the model request.
2. The image model handles the rest of that turn, including follow-up tool calls. A Python tool that produces an image during a text turn can also activate the route for subsequent steps. A notice identifies the chosen target. The normal tool approval and sandbox rules remain in force.
3. A later text-only turn returns to the session model. Earlier image blocks become omission notices for a text-only request. They remain available to a later image-capable request while in context. A direct native video prompt still requires a Google session.
4. Missing credentials, an ambiguous ID, a disallowed route or a declared text-only image target fail the image request. Fix the setting and resend. No text-only retry silently drops the new images.

## Compaction and costs

Manual `/compact`, automatic compaction and deferred Python compaction use the same summarizer selection. Pylon estimates the portable summary input and reserves output space before choosing the helper. It uses the smaller of known catalog limits and local context limits. A missing credential, blocked selector, ambiguous reference or insufficient window produces a notice and uses the session model. A selector equal to the session model also uses that model.

When the auxiliary route is active Pylon sends one tool-free summary request and skips a second native Responses compaction call. If that request fails on the wire, the current history stays intact and Pylon reports the error. Existing transport retry settings apply. The daemon records reported tokens for successful and failed requests under the serving protocol and model. Custom pricing uses the existing `model_prices` rules. A model without rates can report usage without a dollar estimate.

## Reference and tests

Prime Agent `35ca7fa` defines the image decision in `crates/pa-core/src/models/image_model_routing.rs`, its lifetime in `session_engine/wiring.rs`, and summary routing in `session_engine/auxiliary_model.rs` and `session_engine/compact_session.rs`. See also `models/allowlist.rs`, `crates/pa-types/src/ai/thinking_levels.rs` and `crates/pa-models/tests/fixtures/catalog.v1.json`. Pylon adds explicit user-directory authorization and keeps its existing behavior when selectors are absent. The loopback daemon tests in `tests/model_routing.test.ts` exercise routing, switching back, authentication, billing and compaction.
