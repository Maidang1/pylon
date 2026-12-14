# Prime daemon session tree

Run `pylon-agent rpc --prime --daemon` and send one JSON object per line. Commands use the selected session. An optional `activeSessionId` can select a saved session on first use. To change an existing attachment, use `switch_session`. Protocol 7 envelopes preserve the outer request ID.

The wire fields follow Prime [branch navigation](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/branch_navigation.rs) and [session tree](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/session_tree.rs) at `35ca7fa`.

## Browse and label

```jsonl
{"id":"tree","type":"get_session_tree"}
{"id":"forks","type":"get_user_messages_for_forking"}
{"id":"save","type":"set_session_entry_label","entryId":"12","label":"Checkpoint"}
{"id":"clear","type":"set_session_entry_label","entryId":"12","label":null}
```

Use IDs from the responses in place of the example IDs.

- `get_session_tree` returns `data.flatNodes` in journal order, including inactive branches. Each node contains `entry` with string `id`, nullable `parentId`, ISO `timestamp` and `type`. The last visible active entry determines `data.leafId`, which is null for an empty tree. A labeled node also has `label` and ISO `labelTimestamp` alongside `entry`.
- Pylon's [tree projection](../zig/engine/session/tree_entries.zig) supplies the visible parents and labels. The bridge joins it with `session.trace` for timestamps and complete text. User and assistant entries carry `type: "message"` with `message.role`, string `message.content` and millisecond `message.timestamp`. This text view omits provider metadata and attachments. Existing branch summaries expose `summary` and `fromId`. Tool previews, usage, settings, errors and compactions use `custom` entries with a `pylon.*` custom type and `data`.
- `get_user_messages_for_forking` returns `data.messages` as `{entryId, text}` pairs across all branches. The entry ID is the native turn checkpoint accepted by `fork`. Only the first nonempty prompt of a turn qualifies. Steering messages have no independent checkpoint.
- `set_session_entry_label` waits for the native `session.tree` label acknowledgement and returns success without data. Labels persist separately from the journal on saved root sessions. They can target inactive entries and leave the current branch unchanged. Pylon trims whitespace and rejects embedded control characters. Omit `label`, pass null or send an empty string to clear it.

## Navigate locally

```jsonl
{"id":"move","type":"navigate_tree","targetId":"12","summarize":false}
{"id":"history","type":"get_messages"}
```

Selecting a user prompt sends `session.tree` with `action: "edit"`. The response contains `{cancelled: false, editorText: "..."}` with the full prompt. History ends immediately before that turn. Selecting a turn's final assistant reply uses `action: "switch"` and includes that turn in history. The current leaf is a no-op returning only `{cancelled: false}`. Other intermediate entries cannot be targeted. Wait for active work to finish before moving.

The bridge reattaches to the same session to reload history. The Python kernel and workspace stay live. The next prompt continues on the selected branch. An optional string `label` on a move updates the target after navigation. These are separate native operations, so a failed label write leaves the move in effect.

## Summarizing before a move

```jsonl
{"id":"move","type":"navigate_tree","targetId":"12","summarize":true,"customInstructions":"Keep the failing fixture and the test command"}
{"id":"cancel","type":"abort_branch_summary"}
```

Send the second line only to cancel. A summary uses a separate model request and can incur usage. `customInstructions` adds a focus. Set `replaceInstructions:true` together with nonempty instructions to replace the default summary outline. Neither flag changes the main system prompt.

The controller can still read `get_state` and `get_messages` while it waits. The abort command has its own acknowledgement, even when idle. A cancelled move resolves the original request with `cancelled:true` and `aborted:true`. Its previous history and labels are preserved. A completed move returns `summaryEntry` when a divergent path supplied material to summarize. The summary also appears in `get_session_tree` and is included in subsequent model context.

Run `bun test tests/tree_rpc.test.ts` with `PYLON_CLI_BINARY` and `PYLON_DAEMON_BIN` pointing at the desired builds.
