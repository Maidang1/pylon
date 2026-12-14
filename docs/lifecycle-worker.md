# Prime worker sessions in Pylon

Start `pylon-agent rpc --prime --daemon`. Send one JSON object per line and correlate responses by `id`. This process selects one root at a time. A separate controller can observe a running root without cancelling its turn on disconnect.

## Opening and attaching

```jsonl
{"type":"create","id":"new","name":"Check the parser","thinking":"high","subagentEffort":"medium"}
{"type":"attach","id":"view","clientId":"terminal","connectionToken":"first","capabilities":["attach_snapshot","event_sequence","slim_attach","windowed_snapshot"]}
{"type":"get_messages","id":"recent","page":{"from":"end","limit":20}}
{"type":"detach","id":"leave","clientId":"terminal","connectionToken":"first"}
```

- Send `create` first to configure a root. Repeating it returns the selected summary. Use `sessionPath` for a journal or ID, `cwd` for an existing workspace and `sessionDir` for a separate journal directory. A custom directory uses its own local daemon socket and shares user settings. With `noSession:true` a private daemon stores temporary state and cleans it up on normal exit. Combining that flag with an existing session or a separate directory fails.
- `model`, `provider`, `apiKey` and `thinking` configure inference. `systemPrompt`, `appendSystemPrompt`, `skills` and `promptTemplates` configure the prompt. Relative resource paths use the selected workspace. `autonomous` can specify limits, verification commands, a continuation prompt and a subagent keep-alive interval. See [tested request examples](../tests/create_config_worker.test.ts). Use [the native RLM scheduler](agent-delegation.md) to create related workers. A root cannot assume a foreign parent, board or Factory identity.
- A first `attach` can select a saved root by `activeSessionId`. A different ID on an attached controller requires an explicit session switch. The protocol 7 response carries the summary, connection state, transcript and cursor under `snapshot`. `slim_attach` suppresses the duplicate top-level messages and state. `chunked_snapshot` sends rows in subsequent frames. `windowed_snapshot` selects the latest 512 rows with adjustments for tool pairs. Pass `historyBeforeEntryId` as `page.before` for older pages, with the snapshot's `state.leafId` as `historyLeafId` to check the branch. [Image replay](rpc-image-replay.md) restores user and Python output images when the attachments are available. `elide_snapshot_images` omits tool image bytes and preserves user images.
- `resumeCursor` reports whether the client is current. A different worker generation, a cursor ahead of the session or missing event replay requires using the new snapshot. Pylon does not promise a replay buffer across controller restarts.
- `clientId` defaults to `anonymous`. An envelope's client ID takes precedence. Repeating the same ID and token is idempotent. Overlapping connections with the same ID count once. Detach releases that client's input holds and side question. A remaining connection retains the ID. These records live in the controller.

## Recovering the queue

```jsonl
{"type":"acquire_session_input_pause","id":"hold","leaseKey":"editor"}
{"type":"follow_up","id":"queue","message":"Run the focused tests","admissionId":"test-1"}
{"type":"update_snapshot","id":"snapshot"}
```

Keep the resulting `sessionId`. After disconnect, reopen with `--session ID` and use `get_queue` to inspect pending inputs. Send `resume_queue` to run them. Reconnecting alone never submits the parked inputs.

The native daemon checkpoints accepted pending prompts. The controller atomically saves its unsent steering and follow-up entries, images and admission IDs in `rpc-queue.json` under the root's artifact directory. It takes an exclusive local file lock before accepting unsent work and releases it after draining the queue. A second writer must reattach if a checkpoint appeared after it connected. `update_snapshot` also makes a new journal durable and refreshes the native queue. An interrupted in-flight model request cannot be recovered as a transaction. Temporary sessions have no durable queue.

## Stopping work

- `abort_retry` cancels a live retry during backoff or streaming. The bridge emits `auto_retry_start` and `auto_retry_end` with the real attempt and outcome. Use `abort` for an ordinary turn.
- `shutdown` interrupts the selected worker, stops its kernels, preserves schedules and saves pending work. If `daemonShutdown:true` interrupts an active turn, the controller parks a continuation instruction for explicit resumption.
- `kill` normally archives the selected tree, retires its schedules and clears pending work. `rlmCloseReason:"replaced"` retains ordinary schedules. `rlmCloseReason:"shutdown"` follows the shutdown path. Closing the worker emits `session_closed` and exits the stdio process. Other roots stay available.

[Lifecycle tests](../tests/lifecycle_worker.test.ts), [observer tests](../tests/attach_worker.test.ts), [transcript tests](../tests/transcript_worker.test.ts) and [retry tests](../tests/retry_worker.test.ts) use real native processes and local model fixtures.
