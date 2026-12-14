# Prime worker delivery

`pylon-agent rpc --prime --daemon` accepts `worker_deliver_message` on a
selected root session. Use `--session` or `activeSessionId` to select the
receiver. If supplied, `targetActiveSessionId` must match that receiver.
For example, on a connection attached to `review` send

```json
{"type":"worker_deliver_message","id":"r1","targetActiveSessionId":"review","sender":{"sessionId":"remote-1","sessionName":"checker"},"message":"Tests passed","deliveryMode":"follow_up"}
```

The sender is peer metadata. It does not select a local identity or change
the attachment. Use `send_message` for outbound routing to another root or a
child. The worker accepts a missing sender, uses `unknown` in that case
and omits `from` in the receipt. Only `follow_up` selects the follow-up
lane. Other values use `steer`, as in Prime 35ca7fa.

The daemon validates the attachment and shares the durable inbox append and
wake path with `rlm.send`. The response carries the inbox ID (`agentmsg_`
prefix), `source: "agent_message"`, the receiver endpoint, original message,
optional `from`, delivery mode and exactly one status timestamp. An idle
receiver starting a wake reports `delivered` with `deliveredAt`. A busy
receiver reports `queued` with `queuedAt`. A wake scheduling failure after
the write returns `queued` and `wakeError`. The message already exists.

The model gets a short notice. Use `await rlm.inbox.read()` for the original
`message`, rendered `text` and `meta.from`. The label uses session name,
session ID, active session ID, then client ID. A matching parent session ID,
active ID or journal path adds the child label. This label grants no access.
Acknowledging a notice clears its wake and leaves the mail unread. Opening
the workspace after a daemon restart restores outstanding wakes. The
legacy `await rlm.inbox()` still returns just sender session ID and body.

`agent_messages_pause` rejects new mail until resume in the running daemon.
Existing mail survives pause. `agent_messages_clear` removes agent mail and
its outstanding wakes while preserving human input and other inbox classes.
After acknowledgement the native inbox drops the lane, so clear groups
already announced rows under `steering`. Idle suspended input, empty or
oversize bodies (16,384 code points after trimming), closed targets and
failed writes return errors.

Pylon uses the inbox route only, with its existing limit of 20 unread agent
messages. Prime's inbox-disabled direct custom rows, overflow spill and
worker peer transport are outside this method. The local child scheduler
does not receive a separate Prime settle-watcher signal.

Run `bun test tests/delivery_worker.test.ts` against a matching CLI and
daemon. The fixture uses temporary homes and a local model endpoint.
