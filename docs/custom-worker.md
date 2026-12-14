# Custom transcript messages

Use `pylon-agent rpc --prime --daemon`. These requests operate on the selected session and accept the same optional `activeSessionId` as [other controller requests](rpc-compatibility.md).

```jsonl
{"id":"log","type":"append_custom_message","message":{"customType":"review","content":"Review the parser","details":{"owner":"editor"}}}
{"id":"prefix","type":"restore_next_turn","messages":[{"customType":"context","content":"Keep the existing public API.","display":false}]}
{"id":"seen","type":"mark_anthropic_warning_shown"}
```

`append_custom_message` records a custom row with a daemon timestamp, emits `message_start` and `message_end`, and makes the content available as user-level context. The client cannot impersonate the system by supplying a different role. `display` defaults to true. Setting it to false hides the row from the terminal. The journal, model and RPC history can still contain the message.

`restore_next_turn` stages a batch in order. The next accepted turn consumes the pending prefix once. Committed rows then remain in conversation history. Staging messages alone never starts a model request. Invalid batches are rejected as a unit. Internal inbox and RLM terminal notices are reserved for the daemon.

`mark_anthropic_warning_shown` persists an idempotent marker, exposed as `anthropicWarningShown` by `get_state` and `get_connection_state`. A similarly named custom message cannot set it.

[Integration tests](../tests/custom_worker.test.ts) cover process replacement, ordered consumption, display metadata, validation and the marker.
