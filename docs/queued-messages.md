# Editing pending input

While a model is working, send a correction at the next model step or save a task for a later turn. Both actions start immediately if the agent is idle. A standalone Python command or compaction has no model boundary, so new corrections wait for a follow-up turn. A correction never separates a tool call from its result.

| In the main prompt | Effect |
| --- | --- |
| Enter or `/steer TEXT` | Deliver the draft, including images, at the next model boundary |
| Alt+Enter or `/queue TEXT` | Start a separate turn after earlier work |
| `/queue` | List pending messages and count internal notifications |
| `/queue --clear` | Withdraw waiting prompts and keep the current turn running |
| `/queue --abort` | Withdraw waiting prompts and interrupt the current turn |
| Alt+↑ or Alt+↓ | Browse pending text, starting at the newest message, or return to your draft |
| Ctrl+Alt+↑ or Ctrl+Alt+↓ | Move the selected message within its lane |
| Enter while editing | Replace and steer the selected message |
| Alt+Enter while editing | Replace it as a follow-up |
| Clear the selection's text and submit | Withdraw that one message |
| Esc while editing | Leave queue browsing and restore the original draft |
| Shift+Enter or Ctrl+J | Insert a newline |

If another client has already changed or delivered the selected message, the daemon rejects the stale edit and the input stays in the editor. Esc restores the draft you had before browsing. To set aside a draft containing attachments, use [Ctrl+S](prompt-editor.md). The queue strip shows the image count. Editing a caption keeps the original images. If you attach new images during the edit, they replace the old set. Submitting an empty edit without new images withdraws the message. Native video clips require an idle turn, so the composer keeps the draft if you try to queue one. You can queue extracted frames. A queued message beginning with `!` always stays text.

## After a restart

Saved roots keep waiting user prompts under `session-artifacts/ID/queued-prompts.json` with owner-only permissions. This file includes private text and inline image data. A restarted daemon opens the queue paused so that opening a session alone does not incur model charges. Inspect or edit the messages, then use `/queue --resume` to run them. A waiting correction without a running step becomes a follow-up. Both queue clearing commands keep pending inbox wakes. The separate `stop` command also cancels pending wakes. Temporary sessions have no persistent queue.

The daemon removes a prompt from that file when taking it for delivery. A crash during execution can interrupt the in-flight turn. Inspect its transcript before retrying. The [agent inbox](agent-messaging.md) and scheduled heartbeats keep their own state. Internal wakeups do not have editable indices.

## Clients

`prompt.queue_list` and `prompt.queue_resume` reply with `prompt.queue_state`. Clients receive updated snapshots when the queue changes. Rows have a lane (`steering` or `followUp`), a zero-based index within that lane, text and optional `images` as data URLs. To change a row, include its previous text exactly.

```json
{"type":"prompt.queue_mutate","payload":{"lane":"followUp","index":0,"expectedText":"review","mutation":{"type":"replace","text":"review tests first","lane":"steering"}}}
```

For a replacement, omit `images` to retain them, pass `[]` to remove them, or supply new image data URLs. A replacement must contain text or images. Send `prompt.queue_clear` with optional `interrupt: true` to withdraw waiting user messages. `prompt.queue_cleared` reports the withdrawn text in `steering` and `followUp` order.

`mutation.type` also accepts `delete` and `move`. For a move, include a signed `direction` such as `-1`. A `prompt.queue_result` reply reports `applied` or `rejected`. See [Prime RPC](rpc-compatibility.md) for the corresponding flat commands.
