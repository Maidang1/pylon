# Prime daemon RPC model catalog

Run `pylon-agent rpc --prime --daemon` and send one JSON object per line.

```json
{"id":"picker-1","type":"get_model_catalog"}
```

The response has `type: "response"`, the same `id`, `command: "get_model_catalog"` and `success`. A successful response carries `data.models` and `data.configuredProviders`. The optional `activeSessionId` follows the daemon's session selection rules. A different target after attachment requires an explicit session switch. The protocol 7 envelope also works and preserves the outer request ID.

```json
{"type":"command","id":"outer","protocol":{"name":"prime-agent.daemon","version":7},"command":{"type":"get_model_catalog","activeSessionId":"session-id"}}
```

## What the picker receives

- The first response is immediately available from local settings. A background refresh asks each configured provider for model IDs and reported reasoning levels through the native `config.models.list` command. The current provider can also use a custom local endpoint with no key. Only the active provider gets its launch key. All other profiles use their own credentials. The request cannot override the provider, URL or credentials.
- The active model remains visible, including manually selected IDs. Pylon merges each registered provider's latest successful discovery with entries from [`$PYLON_HOME/models.json`](model-routing.md) and IDs pinned in configuration or saved profiles. Use `--offline` to disable discovery. A default endpoint without credentials also skips discovery.
- Model identity is the pair `(provider, id)`. Rows are sorted by these fields. Slashes inside an ID are preserved. `configuredProviders` lists sorted provider and profile IDs with configured or refreshable credentials, including a launch credential for the current provider. A model declared locally can appear without a configured login.
- Descriptors include `name`, `api`, `baseUrl`, `reasoning`, `input`, `cost`, `contextWindow` and `maxTokens`. Local metadata can supply `thinkingLevelMap` and explicit token limits. Provider reasoning levels map to Prime's supported names, with unavailable levels represented by null. Missing metadata uses Prime's custom model defaults of text input, a 128,000-token window and 16,384 output tokens.
- Cost fields use USD per million tokens. Pylon checks endpoint-scoped `model_prices` overrides, local catalog metadata and the built-in price table in that order. A zero can indicate an unknown rate. Model metadata cannot set the request endpoint or credentials. The response omits auth grants, API keys, masked keys, request headers, URL user information, queries and fragments.

## Refresh and failure behavior

Keep stdin open after the response. When all providers settle and the visible catalog changes, the bridge sends `{"type":"model_catalog_changed"}`. Request `get_model_catalog` again for the updated data. Concurrent opens share the discovery already in progress. Reopening within an hour uses the snapshot. Set `refresh:true` or send `reload` to force discovery earlier. A failed background lookup leaves that provider's previous good result in place. Changing accounts invalidates the old scope, including any outstanding replies.

For a one-shot check of the active provider, use `{"type":"get_model_catalog","waitForRefresh":true}`. This version waits for that provider, reports HTTP failure to the caller and uses only local entries for the others.

This is a daemon-mode operation. Ordinary Prime stdio retains `get_available_models`. [Prime's model registry at 35ca7fa](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/model_catalog.rs) broadcasts to all attached clients. Pylon keeps snapshots and notifications per RPC connection so controllers with different launch credentials stay isolated.

See Prime's [model wire type](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-types/src/ai/mod.rs) and [custom model defaults](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/models/custom.rs). After building the native CLI and daemon, run `bun test ./tests/rpc_model_catalog.test.ts`. The test accepts `PYLON_CLI_BINARY` and `PYLON_DAEMON_BIN` for isolated builds.
