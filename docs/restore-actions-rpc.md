# Prime daemon RPC `restore_actions`

Start `pylon-agent rpc --prime --daemon --session SESSION_ID` to restore pending input. The response echoes the request ID for both flat requests and protocol 7 envelopes.

A version 1 request uses Prime's recovery actions. The following JSONL sequence parks the controller before appending the recovered actions so the client can inspect the result.

```jsonl
{"type":"abort","id":"pause"}
{"type":"restore_actions","id":"load","snapshot":{"formatVersion":1,"actions":[{"id":"a","delivery":"next_turn_boundary","payload":{"kind":"turn","text":"Check the diff","records":[{"ownerActionId":"a","role":"primary","message":{"role":"user","content":"Check the diff"}}]}},{"id":"b","delivery":"when_run_idle","payload":{"kind":"turn","text":"Review this image","images":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="}]}}]}}
{"type":"get_queue","id":"show"}
{"type":"resume_queue","id":"run"}
{"type":"wait_for_idle","id":"done"}
```

Use this example on an idle session. On a running session, `abort` interrupts the current turn. Wait for `agent_end` before restoring.

- Success returns `data: {"restored":2}` for the example. It counts admitted actions. Observe execution through the normal turn events and `wait_for_idle`.
- `next_turn_boundary` maps to steering and `when_run_idle` to follow-up. Order within each lane is preserved. The current steering and follow-up modes govern ordinary delivery. Previews in `get_queue` and `session_action_update` show only text. Images remain attached to the queued input.
- As in Prime, the default is to append actions in snapshot order. An empty batch leaves previous work intact. Local editors that intentionally replace both lanes can pass `replace: true` at the top level. An empty replacement clears both lanes. A parked session remains parked.
- A nonempty `payload.preview` labels the queue row. Delivery uses the original `payload.text`. Restored priorities (`pinned`, `user` and `background`) preserve the snapshot order. A new user input passes only a lower-priority suffix. Manual moves remain authoritative.
- Setting `queueVisible` to false changes how abort handles an admission. As in Prime, `get_queue` and the snapshot still list these rows. Both `abort` and `abort_and_send_queued` withdraw them. Visible ordinary steering inputs can participate in the forced batch.
- A custom turn has `payload.customMessage` with a `customType` and string or structured `content`. Its preview and fallback text label the queue. The model receives the content once, at user privilege. The journal and RPC history retain a custom row with the original type, display flag and details. A custom turn always runs separately, as does a turn with `executionPolicy.nextTurnContextTiming` set to `preparation`. Replacing a custom row's text is rejected. Moving or deleting the row is supported.
- Default priority follows the source. A custom row or `agentmsg_` identifier defaults to background, as does a source other than `rpc` or `interactive`. The identifier is only a priority hint. [Deliver actual inbox mail](delivery-worker.md) through the worker inbox.
- A `queueKey` survives restart. Restoring appends rows even when keys repeat. A matching live heartbeat or cron fire, pause or cancellation can withdraw its pending rows across both lanes. A user edit removes the key and preview, so the edit survives a later tick.
- A persistent worker [checkpoints the unsent queue](lifecycle-worker.md#recovering-the-queue), including its labels and images. Opening a checkpoint leaves work parked until explicit resumption. `abort_and_send_queued` groups the current local steering rows into one turn, then drains follow-ups using the configured mode.

## Rejection and data preservation

The handler validates all actions and builds both lanes before publishing either one. It requests a fresh native queue snapshot and refuses to replace a daemon checkpoint, native prompts or internal notices. It also refuses a live turn, a pending restart or ongoing compaction/refinement. It never clears the native queue. Failed validation leaves the local text, attachments and suspension state intact.

Use unique nonblank string IDs, explicit delivery and `payload.kind = "turn"`. An ordinary turn requires string `payload.text`. Blank text requires an image. For a custom turn put any image parts inside the custom content. Images use the existing queued-image codec for base64 PNG, JPEG, GIF and WebP. One invalid image rejects the entire snapshot. Optional records must match `ownerActionId` and describe a single primary user or custom input consistent with the payload. Action IDs are used for validation only.

The inbox keys `inbox:arrival` and `inbox:reminder` and the three daemon-authored notice types are reserved. An invalid row rejects the batch before admission. This RPC cannot reconstruct an in-flight turn, pre-accepted deliveries, extra delivery records, foreign scheduler ownership or nonempty preparation instructions. Only a controller observing its attached session can withdraw rows on native schedule events.
