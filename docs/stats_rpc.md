# Prime daemon session statistics and history

Run `pylon-agent rpc --prime --daemon` and send one JSON object per line. All five reads use the selected session. An optional `activeSessionId` follows the same selection rules as [other daemon commands](rpc-compatibility.md). A protocol 7 command envelope preserves its outer ID.

```jsonl
{"id":"header","type":"get_session_header"}
{"id":"state","type":"get_connection_state"}
{"id":"context","type":"get_session_context"}
{"id":"usage","type":"get_context_tree"}
{"id":"last","type":"get_session_messages","start":-2,"limit":2,"roles":["assistant","tool*"]}
```

## Response data

The field names follow Prime Agent [state getters](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa/crates/pa-daemon/src/state_getters.rs), [connection state](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa/crates/pa-daemon/src/worker/summary.rs) and [session commands](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa/crates/pa-daemon/src/worker/commands.rs) at `35ca7fa`.

| Command | Contents of `data` | Local source and scope |
| --- | --- | --- |
| `get_session_header` | `header` with `type`, `version`, `id`, `timestamp`, `cwd`, `rlmDepth` | Prime v3 projection of the active root. The daemon supplies creation time and workspace even before the journal exists. Depth is zero. Creation-time Git and parent-file metadata are unavailable. |
| `get_connection_state` | Session identity and paths, model, thinking level, service tier, streaming, Bash, compaction, queue modes, actions, goal and counts | Uses the same bridge state as `get_state`. The last active entry in native `session.tree` supplies `leafId`, or null for an empty tree. Suspended input sets `queuedInputSuspended` to true. |
| `get_session_context` | `context.messages`, `thinkingLevel`, `serviceTier` and `model` with `provider` and `modelId` inside `context` | Current bridge history and active settings. Native system instructions and hidden engine items are outside this history. |
| `get_context_tree` | Root node with `id` equal to `root`, `label`, `status`, `model`, `ownUsage`, `totalUsage` and recursive `children` | Native `session.inspect` refreshes the visible RLM roster and root snapshot. Children use task handles and native statuses. |
| `get_session_messages` | `messages` containing `{index,id,message}` rows and `total` | Uses the current `get_messages` history, including completed tool rows. |

## Usage and limits

- Each node's `ownUsage` comes from its native bill. `totalUsage` adds each descendant once using parent session IDs. The Pylon extension `subtaskCount` counts all visible descendants. Removed tasks have no separate deleted-spend ledger. `ownUsageByModel` lists provider, ID and own usage when model attribution is available. A child with one attributed model also carries that model.
- `input` excludes `cacheRead` and `cacheWrite`. `totalTokens` includes both caches and output. `cost` contains known USD subtotals. The additional `requests` and `unpricedRequests` counts distinguish unknown prices from zero cost.
- Root and connection `contextUsage` use the last measured input tokens. The window comes from `PYLON_CONTEXT_WINDOW` or the selected provider and model in [models.json](rpc-model-catalog.md). Without an explicit window the field is omitted. Before measurement, tokens and percent are null. The bridge does not estimate trailing messages.
- `availableThinkingLevels` lists levels the local RPC setter accepts. Provider support can differ. `retryAttempt` tracks live retries, `activeToolNames` reports a running Python cell and `transport` gives the current preference. `heartbeat` remains null. Use `get_heartbeat` for the actual schedule. Message and compaction counts cover display history. The model context uses the compacted summary.
- [Message slicing](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa/crates/pa-daemon/src/session_store/view.rs) first filters by role, then applies zero-based `start` and `limit`. Negative starts count from the filtered end. `total` counts all matches, including when `limit` is zero. Empty roles match nothing. Omitted fields default to all roles, start zero and all remaining rows. Role patterns support literal names, `*` and `?`. Character classes, alternation and escapes are rejected.
- Row IDs use the session ID and unfiltered history position. They survive changes of filter within one projection. They identify display rows within the active branch. Use tree entry IDs for navigation. A supplied `sessionFile` must match the selected journal. Use the [paged transcript](lifecycle-worker.md#opening-and-attaching) to backfill earlier rows, including before a compaction. Switch branches explicitly before reading a different path.

Run `bun test tests/stats_rpc.test.ts` with `PYLON_CLI_BINARY` and `PYLON_DAEMON_BIN` set to the desired builds.
