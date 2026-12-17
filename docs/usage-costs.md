# Usage and estimated costs

Run `/usage` in the TUI to toggle the right-side Usage panel. It shows the current context window, an estimated prompt breakdown (system + instructions, tools / skills / mcp, messages), session cost, token in/out totals, cached tokens and a recent-turn sparkline. Unknown values render as `—` instead of guessing. The panel closes with `Esc` or `/usage`.

Run `/context` for the text summary in the transcript. The first lines show the selected model, latest input size, automatic compaction threshold and cache hit rate. The remaining lines show this session's accumulated usage, each descendant, the tree total and a breakdown by provider and model. Opening a child session shows that session's own usage.

Amounts are estimated USD for model tokens. Tool fees, subscriptions, negotiated discounts and taxes are outside this estimate. A partial total shows the known subtotal and the number of unpriced requests. `cost unknown` means no request in the group had a usable price. A configured zero price counts as known.

## Configure local prices

Add `model_prices` to the existing `$PYLON_HOME/config.json` (normally `~/.pylon/config.json`). Keep the existing model and credential settings. These example rates describe fictional deployments in USD per million tokens.

```json
{
  "model_prices": {
    "responses": {
      "team-model": {
        "base_url": "https://gateway.example/v1",
        "input": 2,
        "output": 10,
        "cache_read": 0.1,
        "cache_write": 2.5
      }
    },
    "anthropic": {
      "team-reviewer": {
        "input": 3,
        "output": 15,
        "cache_read": 0.3,
        "cache_write": 3.75,
        "cache_write_1h": 6
      }
    }
  }
}
```

- Provider and model IDs must match exactly. An optional `base_url` restricts a rate to one endpoint. Without it the override applies to that model on every endpoint using that provider.
- Input and output rates are required. Cache rates are required when the corresponding bucket has tokens. Rates must be finite and nonnegative. A malformed matching override makes the request unpriced.
- Pylon reads the local prices when recording each request. Saving model settings preserves them. The selected model, helper model and explicit subagent overrides use their own rates.
- Without an applicable override, Pylon uses exact entries for the standard OpenAI Responses and Anthropic Messages endpoints from Prime Agent `35ca7fa`, `crates/pa-models/tests/fixtures/catalog.v1.json`. This fixed snapshot is an estimate and can age. Other endpoints and unlisted model names remain unpriced. No catalog download or price lookup runs in the background.

## How the numbers add up

Pylon's `input_tokens` includes cache reads and writes. Uncached input is the remainder after subtracting both. Adding input and output gives total tokens. The four separately priced buckets are uncached input, output, cache reads and cache writes. For instance, 12,000 input tokens with 4,000 reads and 7,000 writes leave 1,000 ordinary input tokens. With 100 output tokens at the sample Responses rates, the estimate is $0.0209.

Responses uses the returned service tier when available, otherwise the requested tier. Prime's flex multiplier is 0.5. Priority is 2, or 2.5 for `gpt-5.5`. These multipliers apply to the supplied base rates. Anthropic merges message-start and message-delta usage and charges one-hour writes separately when reported.

A missing input or output count leaves the request unpriced. Reported zeros remain meaningful. Model steps, review, verification by a model, compaction and refinement count when model usage is recorded. Empty replies and failed responses with reported usage can incur cost. Private `/btw` conversations stay out of the session journal and totals.

## Replay and API

Each journal `usage` row stores the request's provider, model, service tier, reported token buckets, `price_source` and optional `cost_usd` breakdown. There is no endpoint or credential in that row. Historical costs survive rate changes, model switches, compaction and undo. Older rows without costs keep their original token counts and appear as unpriced.

- `llm.usage` includes the step fields and cumulative `billing`. `session.snapshot` and each `rlm.tree_update` node also expose `billing`.
- `billing.own` contains this session's counts, `requests`, `unpriced_requests` and `known_cost_usd` with `input`, `output`, `cache_read`, `cache_write` and `total`. `billing.by_model` groups those values under `provider`, `model` and `usage`.
- Root `session.inspect` refreshes the caller's tree before returning the snapshot. Add each node's own usage once. Child journals supply archived counts, so the last lifecycle snapshot cannot double-charge a child. A legacy child with only rounded tokens prevents an exact tree total.
