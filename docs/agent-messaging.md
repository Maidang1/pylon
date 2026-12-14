# Agent messages

Use `rlm.send` to contact an existing agent. A send never creates a missing session. To find another root from a root in the same workspace, opt into external addresses.

```python
peers = await rlm.agents(include_external=True)
peer = next(p for p in peers if p["relationship"] == "external" and p["name"] == "Review desk")
receipt = await rlm.send(peer["id"], "Please review the retry test", delivery_mode="follow_up")
print(receipt)
```

An external entry has `id="session:<session_id>"`, `session_id`, `name`, `loaded` and `relationship="external"`. The explicit address selects the exact root. A bare root ID or unique title works too. A live ID can be abbreviated by suffix, a saved ID by prefix. Ambiguous selectors, archived roots, self delivery, broadcasts and unknown targets fail. Messages have a 16,384 character limit after trimming.

`await rlm.agents()` still returns just the live family. A child can contact its parent and siblings without gaining access to other roots. A task handle such as `rlm-4` belongs to its own family and cannot be used to inspect or control another tree. Board mentions stay local to the tree.

## Receive and reply

```python
summary = await rlm.inbox.count()
messages = await rlm.inbox.read(sender="Planner", inbox_class="agent-message")
for row in messages:
    if row.get("sender_kind") == "external":
        await rlm.send("session:" + row["sender_session_id"], "Review complete")
```

The inbox is local to the recipient. An exact sender name or session ID, an inclusive `since_ms` and an exclusive `before_ms` can narrow the read. Only matching rows are drained. The original `await rlm.inbox()` drains all unread messages as pairs of `sender_session_id` and `message`. A direct child's `send("parent", ...)` keeps the existing parent notice and inbox behavior.

External delivery writes the message and pending wake atomically to the recipient's `session-artifacts/<id>/inbox.json` before acknowledging it. An idle recipient starts a model turn. The default `steer` lane joins a busy turn between complete model steps when possible. `follow_up` waits for the current turn to finish. Notices coalesce by lane, contain a count and tell the model to read the inbox. A body beginning with `!` is never executed as a command. Reading the mail before a pending wake makes the wake unnecessary.

The daemon retries outstanding wakes when it reopens the workspace. A successful model step acknowledges the notice and leaves unread mail available. A crash between model acceptance and the local acknowledgement can repeat a notice. The message keeps its original ID. Explicitly stopping a root clears queued wakes and preserves unread mail. Ephemeral runs keep artifacts inside their temporary directory.

## CLI and daemon

```sh
pylon-agent send --from Planner "Review desk" --follow-up --json --message "Check the retry test"
pylon-agent send --from Planner child:auditor "Continue the audit"
```

`--from` requires a live root in the client's workspace. The receiver can be offline. Without `--from`, the CLI keeps its existing human input behavior, including `--steer`, `--follow-up` and `stop`. The daemon's `rlm.send` takes `target`, `message`, optional `from` and optional `delivery_mode` (`steer` or `follow_up`). A direct protocol client omitting `from` is identified as `client:<connection id>`. The Python tool always derives identity from the executing session.

`rlm.sent` includes `id`, `session_id`, `sender_session_id`, `arrived_at_ms`, `delivery`, `delivery_mode` and `delivery_status`. For root mail, `delivered` means a wake started and `queued` means delivery has been admitted behind ongoing work. Neither status promises a model response. A failed write returns an error. If the message was saved but starting the wake failed, `wake_error` explains the failure and the CLI exits nonzero.

## Pausing or clearing incoming mail

In `rpc --prime --daemon`, call `agent_messages_status`, `agent_messages_pause` or `agent_messages_resume`. Pass `activeSessionId` for one loaded root. Without a selector, pause and resume update the currently loaded roots in this workspace. The pause lasts until resume or daemon restart. Existing unread mail remains intact.

`agent_messages_clear` removes unread agent messages from the specified root or the attached root by default. It preserves heartbeat and Bash notifications. It cannot recall delivered content from model history. Use `clear_queue` for waiting human prompts. See [RPC controls](rpc-compatibility.md#control-incoming-agent-messages) for the native request and response.

## Resuming a child

From `/sessions`, select a nested task and press Space to send a follow-up. The client supplies the loaded root as `from` and the immediate parent as `parent_session_id` with `target: "child:ID"`. The daemon checks the ancestry and restores the delegation chain from the root before sending. This addressing option belongs to the local client. Python agent callers still use their own family scope.

Send to a task handle, child session ID or `child:<unique name>` to run another turn in a completed child's conversation. Reopening requires the saved delegation in `agent-route.json`. It preserves the parent's write scope, checks canonical paths, restores verification, model and task instructions, then reuses the scheduler's admission and conflict checks. A killed, failed or interrupted task stays closed. Old journals without a recorded grant and factory workers cannot be reactivated after a restart. In-flight child work is never replayed automatically. Only the durable root inbox retries wakes.

## Reference

Prime Agent revision `35ca7fa` implements the CLI in `crates/pa-cli/src/daemon_command.rs`, the supervisor and saved-session fallback in `crates/pa-daemon/src/{messaging,session_catalog,rlm_ledger}.rs`, and durable inbox admission in `crates/pa-daemon/src/worker/input.rs`. Its Python family API is registered in `crates/pa-core/src/session_engine/agent_messaging.rs`. Pylon exposes explicit peer addressing through its existing RLM SDK and limits lookup and wake to the canonical workspace.
