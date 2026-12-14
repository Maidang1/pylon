# Prime RPC and headless output

The native CLI speaks two protocols over UTF-8 JSON Lines on stdin and stdout. Both use the selected local `pylond` socket and workspace. No HTTP port is opened for RPC. Use a trusted controller with the same access as the local user.

| Invocation | Protocol |
| --- | --- |
| `pylon-agent rpc` or `pylon-agent --mode rpc --native` | Native Pylon commands, replies and journal events |
| `pylon-agent --mode rpc` | First nonempty line selects the protocol for the connection. A dotted type such as `session.create` selects native, otherwise Prime |
| `pylon-agent rpc --prime` or `pylon-agent --mode rpc --prime` | Prime flat commands, responses and streaming events |
| `pylon-agent rpc --prime --daemon` or `pylon-agent --mode rpc --daemon` | Prime commands with persistent Pylon schedules, heartbeats, messaging and session observation |
| `pylon-agent --mode json --prime -p "one" "two"` | One Prime v3 session header and agent events for each prompt, without RPC acknowledgements |
| `pylon-agent --mode text --prime -p "one" "two"` | Run both prompts in one session and print only the final answer |
| `pylon-agent exec --jsonl` or `pylon-agent --mode json` | Original Pylon JSONL, starting with `session.snapshot` and its `session_id` |
| `pylon-agent exec`, `-p` or `--mode text` | Existing Pylon text runner, which joins words into one prompt |

For Prime print mode, place `--prime` immediately after `json` or `text`. A single `-` or no positional prompts reads stdin as one prompt. Use `--` before prompts that start with a dash. Text failures write diagnostics to stderr and exit 1. Interrupted print turns exit 130. A JSON header describes the current adapter run, with the Pylon session ID and workspace, the start timestamp and root depth 0. The on-disk journal stays in Pylon format.

## Running a controller

Start `pylon-agent --mode rpc --no-session`. Send each object as a separate line and keep stdin open through the last `agent_end`. To inspect the initial state without a model request, run

```sh
printf '%s\n' '{"id":1,"type":"get_state"}' | pylon-agent --mode rpc --no-session
```

An interactive request and its first three output lines look like this.

```json
{"id":"a","type":"prompt","message":"Describe the current workspace"}
```

```jsonl
{"id":"a","type":"response","command":"prompt","success":true}
{"type":"agent_start"}
{"type":"turn_start"}
```

Admission is acknowledged after `turn.accepted`. Provider errors can still arrive in an assistant message with `stopReason:"error"` and `errorMessage`. Consume `message_start`, `message_update`, `message_end`, `turn_end` and finally `agent_end`. Each update includes the current `message` and a slim `assistantMessageEvent` with a content index and a text or thinking start, delta or end. Python cells produce `tool_execution_start`, `tool_execution_end`, a `toolResult` message and a `turn_end.toolResults` entry. The last event includes the run's messages and carries `aborted:true` only on interruption.

Correlate replies by `id`. A missing or null ID is omitted. Successful commands without a return value omit `data`. A real null return value, such as cycling a single model, is serialized as JSON null. A failed command returns `{"type":"response","command":"prompt","success":false,"error":"prompt requires a message"}` for a missing message. Malformed Prime input gets a `parse` error and the next line is still processed. Native malformed input exits 1. Session metadata and compaction events can precede the corresponding response.

Prime EOF drains explicit turn and idle waits first. When no such reply is pending, EOF cancels a turn started by this controller and detaches. An observer leaves the originating client’s turn running. Native EOF flushes synchronous replies with `rpc.flush` and leaves persistent work with the daemon. A lost connection is an error. With `--no-session`, a private daemon stores journals in a temporary directory and is stopped on exit. It shares the selected home configuration. It does not resume saved sessions.

## Commands and mapping

All command fields are top-level. Use `{"type":"set_thinking_level","level":"high"}`, for example. Native envelopes retain `{type,session_id,seq,payload}`, with direct replies at sequence 0.

| Prime command | Behavior |
| --- | --- |
| `create`, `attach`, `detach` | [Open a worker and negotiate protocol 7 snapshots](lifecycle-worker.md). The daemon adapter supports named clients, overlapping tokens, attach during a running turn and explicit cursor status |
| `update_snapshot`, `kill`, `shutdown` | [Checkpoint pending inputs or close the selected tree](lifecycle-worker.md#stopping-work). Shutdown preserves schedules |
| `delete_saved_session` | [Delete an unloaded saved root](deletion-worker.md) by exact journal path |
| `worker_deliver_message` | [Deliver to the selected inbox](delivery-worker.md) or select a target on first use |
| `get_semantic_edges` | [Read recorded model request links](edges-worker.md) for the session and its children |
| `set_mcp_static_token`, `remove_mcp_connection`, `replace_acp_mcp_servers` | [Manage trusted credentials or a session-scoped registry](connections-worker.md) |
| `append_custom_message`, `restore_next_turn`, `mark_anthropic_warning_shown` | [Persist custom rows, pending context and a warning marker](custom-worker.md) |
| `set_transport` | [Choose a Codex streaming preference](transport-worker.md) for subsequent requests |
| `abort_retry` | Cancel only an active retry, including during backoff. Observe `auto_retry_start` and `auto_retry_end` |
| `prompt` | Requires `message`. Accepts `images` entries with `type:"image"`, `mimeType` and base64 `data`. Ordinary text goes through literal `prompt.submit`, including a leading `!` |
| `prompt_and_wait`, `wait_for_idle`, `wait_for_headless_completion` | [Daemon mode](#waiting-for-a-turn) can await a final result, wait with a timeout or collect autonomous counters |
| `acquire_session_input_pause`, `release_session_input_pause` | [Hold this controller's queue](#holding-and-cancelling-input) in daemon mode while a caller inspects or edits pending work |
| `cancel_prompt_admission` | In daemon mode look up a caller-supplied `admissionId`, optionally removing an unsent prompt or interrupting its own running turn |
| `retire_continuations` | In daemon mode pause an active durable goal after interruption, preserving its objective and schedules |
| `abort_and_send_queued` | In daemon mode stop the active turn, keep undelivered inputs and start the queue when the turn settles |
| `steer`, `follow_up`, `abort` | Queue text during a run, or use `prompt.streamingBehavior` of `steer` or `followUp`. Abort stops native work and parks pending input until the next prompt |
| `clear_queue`, `abort_and_clear_queue` | Withdraw waiting prompts, optionally interrupting the active turn |
| `get_queue`, `mutate_queued_message`, `resume_queue` | Read both queue lanes, edit a preview with an exact text guard, or resume parked work. Changes emit `session_action_update` |
| `set_steering_mode`, `set_follow_up_mode` | `mode` is `one-at-a-time` or `all`. Follow-ups in an all-mode batch are joined with newlines |
| `get_state`, `get_messages`, `get_last_assistant_text`, `get_session_stats` | Current model, session, queues, goal summary, [paged display history](lifecycle-worker.md#opening-and-attaching), text, counts, usage and known cost. Input tokens exclude separately reported cache reads and writes |
| `get_commands` | User-visible skills and templates from `skills.state`. Send `/skill:NAME args` or `/TEMPLATE args` as a prompt to run `skill.invoke` |
| `set_session_name` | Trim `name`, persist it and emit `session_info_changed` |
| `rename`, `rename_saved_session` | In daemon mode `rename` returns the active row from `list`. Use `rename_saved_session` with `name` and the exact `sessionPath` from `get_state.sessionFile` to rename a root in the same workspace without switching to it |
| `restore_actions` | [Restore a v1 snapshot](restore-actions-rpc.md) of steering and follow-up turns, including keyed, custom and direct rows. The default appends in order. Explicit replacement is available. Validation failure preserves both lanes |
| `list_kernel_bash`, `tail_kernel_bash`, `kill_kernel_bash` | [Inspect or stop jobs](kernel-bash-rpc.md) by activity ID in the selected session's live Python kernel. Also available in the terminal via `/shells` |
| `factory_activity` | [Read the library, runtime graphs and reports](factory-activity-rpc.md) in daemon mode. Run a registered spec, stop or resume owned work and watch a run. Workspace overview exposes activity summaries |
| `new_session`, `switch_session`, `clone` | Create, open a Pylon ID or file via `sessionPath`, or copy the current branch. A failed replacement preserves the old attachment |
| `get_fork_messages`, `fork` | Use the returned `entryId` to fork before a native turn. Pylon supplies turn labels, which can abbreviate long or multiline input |
| `export_jsonl`, `import_jsonl` | Export the current path as a linear Prime v3 transcript. Supply `inputPath` and optional `cwdOverride` for import. Use `allBranches:true` for a new v2/v3 tree |
| `export_html` | Export the native transcript in the session workspace. Optional `outputPath` must end in `.html`. Existing files are preserved |
| `get_available_models`, `set_model`, `cycle_model` | Discover the selected provider's models, validate `provider` and `modelId`, or cycle within that catalog. `direction:"backward"` wraps to the previous model. Switching providers discards the previous launch key. Offline discovery lists the current model only |
| `set_thinking_level`, `cycle_thinking_level` | Set `level` or cycle the current model's reasoning choices. A model with no levels returns null. Unknown routes use the general off through max list. Changes emit `thinking_level_changed` |
| `set_auto_compaction`, `set_auto_retry` | Require a boolean `enabled`. Affect the live model loop and save defaults to owner-only `$PYLON_HOME/rpc-settings.json` for Prime RPC and print, including temporary sessions |
| `bash`, `abort_bash` | Run one user command under the attached session policy, or cancel this connection's command. Daemon mode also accepts `execute_bash` and `execute_bash_and_wait` |
| `compact`, `abort_compaction` | Forward optional `customInstructions` to `compact.run`, emit `compaction_start` and `compaction_end` and return the committed summary or a failure. RPC prompts also recognize `/compact` |
| `refine` | Request native proposals for review. Accepts `global` and `instructions` for a new review, or `rollbackId` for a preview |

Use `--cwd DIR`, `--daemon-socket PATH`, `--session ID|PATH`, `--resume ID|PATH` or `--continue` to choose the target. Session selectors imply Prime mode. Provider, model, thinking, search and resource options use the Pylon launcher. `--offline` disables catalog lookup and automatic OAuth refresh. Model inference still uses the configured endpoint. See [provider login](provider-login.md).

### Editing pending input

The Prime worker queue commands are available in both `--mode rpc` and `rpc --prime --daemon`. The queue belongs to the selected conversation. While a turn is running, send one request per line and wait for its response. The examples assume an initially empty queue.

```jsonl
{"id":"1","type":"steer","message":"Check the diff"}
{"id":"2","type":"follow_up","message":"Run the tests"}
{"id":"3","type":"get_queue"}
{"id":"4","type":"mutate_queued_message","lane":"steering","index":0,"expectedText":"Check the diff","mutation":{"type":"replace","text":"Review the changes","lane":"followUp"}}
{"id":"5","type":"mutate_queued_message","lane":"followUp","index":1,"expectedText":"Review the changes","mutation":{"type":"move","direction":-1}}
{"id":"6","type":"mutate_queued_message","lane":"followUp","index":1,"expectedText":"Run the tests","mutation":{"type":"delete"}}
```

`get_queue` returns `data.steering` and `data.followUp`. Each is an array of strings. Use the zero-based index within the chosen lane and copy the preview into `expectedText`. For a move, `direction` is a signed offset and the two positions swap. A replacement can change lanes and then joins the end of the destination. A replacement must contain text or images. Omit `mutation.images` to retain the previous images, pass an empty array to remove them, or supply new `{type:"image", mimeType, data}` entries. The queue preview shows the caption. The model receives the images along with it.

An edit returns `data.status` of `applied` or `rejected`. A stale preview, missing replacement text, zero offset or out-of-range position returns `success:true` with `status:"rejected"`. Read the queue again before retrying. A malformed lane, index or mutation type returns `success:false`. The wire behavior follows Prime's `pa-daemon/src/queue_commands.rs` and `worker/commands.rs`.

Each changed action snapshot produces a flat event, which may precede the response. `get_state.sessionActions` uses the same fields. In these snapshots the second lane is plural, `followUps`.

```jsonl
{"type":"session_action_update","actions":{"queuedCount":2,"steering":["Check the diff"],"followUps":["Run the tests"],"active":{"kind":"turn","phase":"running"}}}
```

The adapter reads `prompt.queue_list` and listens for `prompt.queue_state`. Each lane shows the daemon's human input first and then any unsent RPC messages. Internal inbox wakes contribute to `queuedCount` without taking a visible index. Native rows use `prompt.queue_mutate` and its guarded `prompt.queue_result`. Swapping a native row with a local row commits the local change only after native acceptance. An RPC follow-up stays local until its turn. Withdrawing admitted steering removes its native copy before a local lane change. Delivery consumes a native row through the queue broadcast, so an identical message still waiting locally remains intact.

`clear_queue` withdraws the waiting prompts while the current turn continues. `abort_and_clear_queue` also interrupts it. Both reply with the removed captions in `data.steering` and `data.followUp`, including the native and local rows. Unread inbox wakes remain queued. Use `agent_messages_clear` separately for incoming mail.

After `abort`, pending prompts are parked and `queuedInputSuspended:true` appears when idle. An applied edit, `resume_queue`, or a new prompt can restart local work. A rejected edit leaves it parked. `resume_queue` fails with `No queued work to resume` for an empty queue. A restarted daemon may restore suspended human input from its checkpoint. Use `resume_queue` to trigger `prompt.queue_resume`. In persistent daemon mode, [unsent controller entries](lifecycle-worker.md#recovering-the-queue) also survive process exit and wait for explicit resumption. Temporary and in-process RPC queues remain local to the process. Use a daemon build with the queue protocol for these operations.

### Bash under the session policy

Prime `35ca7fa` exposes the Bash executor in `pa-daemon/src/user_bash.rs`. Its in-process `rpc/session_commands.rs` reports a missing backend. Pylon extends both Prime transports with an awaited `bash` command. Keep stdin open for its response.

```jsonl
{"type":"bash","id":"inspect","command":"pwd","excludeFromContext":true}
{"type":"get_state","id":"state"}
{"type":"abort_bash","id":"stop"}
```

The bridge uses `consult.bash` in the selected workspace. The daemon applies its current permission mode, sandbox and pre-tool hooks. The bridge never changes mode or grants permission. A private approval request is explicitly rejected and the request fails. To review a command interactively, use a native client. Bash does not trigger a model request.

- `bash` and daemon `execute_bash_and_wait` return `data` with `output`, `exitCode`, `cancelled` and `truncated`. A nonzero exit is a completed process. A cancelled command omits `exitCode` and returns any preview already received.
- Daemon `execute_bash` is acknowledged when native execution starts. Consume `session_event` frames with `activeSessionId` and nested `event`. Expect `bash_start`, zero or more `bash_output` events carrying `chunk`, and `bash_end`. Optional `runId` and a true `transient` flag are echoed on start and end. A cancelled end has a null exit code.
- `get_state.isBashRunning` tracks this connection's one Bash slot. Concurrent Bash calls fail. `abort_bash` targets only that slot via `consult.cancel`, independently of model work. It acknowledges an idle slot too. The original request or stream still gets its terminal result.
- Non-transient results appear as `bashExecution` in this attachment's `get_messages`. Unless `excludeFromContext` is set, the next accepted ordinary prompt includes the results once as quoted JSON. A skill invocation or a model change within this session leaves them pending. `transient:true` suppresses both history and model input. Disconnecting or switching to another session loses unsent results. Pylon has no separate durable Bash entry or output spill file. The side executor has a 120-second timeout and returns a tail of up to 50 KiB or 2,000 lines.

### Manual compaction and refinement

Both commands require an idle model turn and serialize on the native session. The controller keeps reading requests while the model works. Do not switch sessions or start another turn during a rebuild.

```jsonl
{"id":"summary","type":"compact","customInstructions":"Keep test results"}
{"id":"check","type":"get_state"}
{"id":"cancel","type":"abort_compaction"}
```

`get_state.isCompacting` stays true until settlement. `abort_compaction` acknowledges the cancellation request immediately. It sends `stream.interrupt` only for a manual run owned by this connection before the summary event. The native interrupt can also pause an active long-running goal. A cancelled attempt emits `compaction_end` with `aborted:true` and fails the original request. A committed summary wins a late cancellation. A slash prompt is acknowledged once and reports a later failure as an `error` event.

The successful response and end event share `summary` and `firstKeptEntryId` (the new journal summary ID). When available, `tokensBefore` is the last measured context input count. Pylon replaces the live messages with a `compactionSummary` row. Replayed native summary events contain only the summary text and journal ID, so the adapter cannot recover the original custom instructions or Prime's optional file details from them.

Send `{"id":"review","type":"refine","global":false}` to generate edits. A result contains the actual `proposals`, `status` (`pending_review` or `no_changes`), `requiresReview`, `scope` and `appliedEdits:[]`. The first proposal supplies the preview ID and any summary, rationale and expected outcome. A separate native reviewer can inspect each diff and use `refine.apply` or `refine.reject` with the proposal ID. A `rollbackId` requests a native rollback preview only. Pass `instructions` as a string to focus this review. The rollback path previews the recorded reversal and rejects custom instructions.

### Model identity

`get_state.model`, model selection results and assistant messages use the following API names. An explicit launch model, a saved provider model or the daemon's resolved configuration takes precedence over built-in defaults.

| Provider | Prime API | Default model |
| --- | --- | --- |
| `responses` | `openai-responses` | `gpt-5.2-codex` |
| `anthropic` | `anthropic-messages` | `claude-sonnet-4-6` |
| `google` | `google-generative-ai` | `gemini-2.5-flash` |
| `chat_completions` | `openai-completions` | `gpt-4o-mini` |

`set_model` accepts a stored provider ID, a built-in provider, or a launcher alias such as `gemini`, `chat-completions` or the API name. The target needs a stored login, API configuration or its own environment credential. The daemon checks the target catalog before switching. For example, send `{"type":"set_model","provider":"google-generative-ai","modelId":"gemini-2.5-flash"}`. A rejected model leaves the previous selection in place.

### Exchanging JSONL transcripts

Use `export_jsonl` on an idle session. It writes a new owner-only file under the selected workspace by default and returns `data.path`. A pre-existing file is left intact. The header and message chain follow the Prime v3 JSONL layout. The export includes the messages available to `get_messages`, which can contain code, tool output, assistant reasoning and inline images. After compaction this starts at the current summary. Pylon’s native `session.export` retains its own archive format.

`import_jsonl` follows the active branch into a [managed copy](session-import.md). The optional `cwdOverride` selects the destination workspace. Reopening a file uses its existing managed session. Set `listBranches:true` to read the leaves of a Prime v2/v3 file without switching sessions. Pass a `branchId` from that list in a separate import to create an independent copy of that path and any mappable labels. Use `allBranches:true` instead to copy the entire mappable v2/v3 tree into a fresh session. Combine it with `cwdOverride` if needed. The three branch options are mutually exclusive. Use `get_session_tree` and `navigate_tree` with the newly created local entry IDs. A successful import returns `cancelled:false`. A failed import leaves the prior session attached. Export does not transfer kernel state, sibling branches or custom history labels.

## Explicit daemon mode

Run `pylon-agent rpc --prime --daemon --cwd DIR` and optionally pass `--daemon-socket PATH` and `--session ID`. This mode connects to the selected Pylon service, starting it if needed. It leaves an already running service in place even if the installed binary has changed. The CLI flag conflicts with `--native` and `--no-session`. To open a temporary worker send `create` with `noSession:true` as the first request. Ordinary Prime RPC keeps the in-process behavior described below.

Read-only catalog commands work before a conversation is selected. `get_state` selects or creates the controller's root and returns its full Pylon ID as both `sessionId` and `activeSessionId`. A first targeted session command can select an existing root by full ID. To change the owner for prompts, heartbeat creation or schedule creation, send `switch_session` with `sessionPath` or start with `--session`. A different explicit target on these commands fails without sending work to the current conversation.

Send flat JSONL or a Prime v7 command envelope for the supported operations. The outer ID correlates the reply. `clientId` does not override the native socket identity.

```jsonl
{"type":"command","id":"a","protocol":{"name":"prime-agent.daemon","version":7},"command":{"type":"list","all":true}}
{"id":"b","type":"get_state"}
{"id":"c","type":"set_heartbeat","schedule":"30m","prompt":"Review the build","deliveryMode":"follow_up"}
{"id":"d","type":"update_heartbeat","action":"pause"}
{"id":"e","type":"list_heartbeats"}
{"id":"f","type":"update_heartbeat","action":"clear"}
{"id":"g","type":"add_schedule","schedule":"in 2h","prompt":"Review the test results"}
{"id":"h","type":"list_schedules","includeInactive":true}
```

Both names in each row use the same response data. The response's `command` echoes the requested name. Supply actual IDs from the responses for subsequent commands.

| Prime commands | Native request and returned data |
| --- | --- |
| `list` | `session.list` returns `{sessions}` for active workspace roots. `all:true` includes saved roots in the workspace |
| `get_heartbeat` / `heartbeat_get` | `long_tasks.get` for the current conversation or `schedule.list` for another owner. Returns `{heartbeat}` with the default user job or null |
| `list_heartbeats` / `heartbeats_list` | `schedule.list` returns active and paused heartbeats as `{heartbeats:[{job,sessionName}]}`. Includes agent-owned reminders |
| `set_heartbeat` / `heartbeat_set` | `schedule.add` with `current_heartbeat:true` replaces the marked default. Takes `prompt`, optional `schedule` (default `every 5m`) and optional `deliveryMode` (`steer` or `follow_up`). Inherits an existing delivery mode, otherwise defaults to `steer`. Returns `{heartbeat}` |
| `update_heartbeat` / `heartbeat_update` | `schedule.heartbeat` for the attached default or `heartbeat.manage` for an identified remote job. Send `action` of `pause`, `resume` or `clear`. Returns `{heartbeat}` or a null heartbeat if absent |
| `manage_heartbeat` / `heartbeat_manage` | `heartbeat.manage` with `jobId` and `action` of `pause`, `resume` or `stop`. Returns `{heartbeat}`. Specify `activeSessionId` for another owner or to disambiguate a job |
| `add_schedule` / `cron_add` | `schedule.add` with `schedule` and `prompt`. Returns `{job}` after a matching `long_tasks.result` |
| `list_schedules` / `cron_list` | `schedule.list` returns `{jobs}` including heartbeat jobs. Set `includeInactive:true` for retained inactive jobs |
| `cancel_schedule` / `cron_cancel` | `schedule.cancel` by `jobId`, optionally scoped by `activeSessionId`. Returns the cancelled `{job}` from `schedule.cancelled` |
| `get_rlm_children` | The current parent's latest `rlm.tree_update` and observed native sequence as `{children,eventSequence}` |

The unfiltered schedule and heartbeat catalogs cover the selected daemon's loaded roots, including other projects. Filter with the full `activeSessionId`. Job IDs, status, prompts, run counts and due dates come from Pylon. Recurring intervals use `every 30s` or `each 2 hours` with a 10-second minimum. Heartbeats also accept `30m`, recurring UTC cron expressions and aliases such as `@daily`. Prime cron requests require both day fields to match. Ordinary schedules accept `in 10m`, `at 2099-01-01T09:00:00Z`, UTC five-field cron and the native aliases such as `@daily`. Catalog reads normalize intervals to seconds and one-shot times to absolute timestamps. The adapter omits unavailable creation and update times and unattached journal paths. Pylon removes a stopped user heartbeat. The reply reports its confirmed cancellation using the previous job details. If a remote catalog has multiple user heartbeats without a visible default marker, specify the job ID or attach to the owner.

### Holding and cancelling input

Use one `rpc --prime --daemon` process to coordinate callers. Each caller supplies a `clientId` on the request or the protocol 7 envelope. The envelope owner takes precedence. An omitted owner identifies the default caller on this connection.

```jsonl
{"id":"1","type":"acquire_session_input_pause","clientId":"editor","leaseKey":"check"}
{"id":"2","type":"prompt","message":"Review the diff","admissionId":"review-1"}
{"id":"3","type":"cancel_prompt_admission","admissionId":"review-1","cancelOwned":true}
{"id":"4","type":"release_session_input_pause","clientId":"editor","pauseId":"<pauseId from response 1>"}
```

- Reacquiring the same key for the same client returns the same `pauseId`. Other clients can hold their own pauses. Only the owner can release a known pause. Releasing an unknown ID has no effect.
- A hold stops this controller from sending queued input. It leaves the running turn, previously forwarded steering, other connections and scheduled jobs alone. The last release lets the queue proceed unless an abort or native checkpoint already suspended it. Release before using `prompt_and_wait` or `resume_queue`.
- `cancel_prompt_admission` returns `status:"owned"` for an active prompt or a message still in the local queue. Pass `cancelOwned:true` to withdraw it or interrupt the turn it owns. Removing a queued message preserves its neighbors. A merged batch runs as one turn. An unknown or settled ID gets `status:"unknown"`. Forwarded steering belongs to the daemon and is no longer individually cancellable by this ID. Use `mutate_queued_message` with a matching preview to withdraw a pending native item.
- Pauses and admission IDs belong to this controller and session. Reconnecting to the same root for a model switch preserves the local queue. Switching to another root or closing stdin can discard local input.
- `retire_continuations` pauses the selected durable goal, including while observing a turn started by another client. Retirement leaves completed goals, schedules and heartbeats alone. To cancel an ordinary prompt use `abort` and `wait_for_idle`.

### Waiting for a turn

With `pylon-agent rpc --prime --daemon`, send each request on its own line. Keep reading events while a request is pending.

```jsonl
{"id":"run","type":"prompt_and_wait","message":"Check the current branch"}
{"id":"poll","type":"wait_for_idle","timeoutMs":500}
{"id":"result","type":"wait_for_headless_completion","waitForRlmQuiescence":true}
```

- `prompt_and_wait` starts an idle conversation and replies once after `agent_end`. A failed or interrupted run returns `success:false` with its error. Use `steer` or `follow_up` for a busy conversation and `compact` for a summary.
- `wait_for_idle` returns success without data once the current turn, Bash and maintenance have settled. Add `waitForRlmQuiescence:true` to include queued and running descendants. An expired `timeoutMs` returns `data:{"timedOut":true}` and leaves the work running. A zero timeout checks immediately.
- `wait_for_headless_completion` uses the same wait conditions. On completion it returns autonomous usage, limits, gates, failed attempt counts (reset on success) and `outstandingBackgroundJobs`. A live background shell contributes to the count and can outlive the turn. Only a failed or interrupted turn sets `lastTurnError`.
- `abort_and_send_queued` acknowledges the stop request. Use `wait_for_idle` to await the new turn. `abort` alone leaves pending input parked. Queries and cancellation stay available while waiting. Finish the pending requests before switching sessions or branches.

### Inspection and branch navigation

- [Session context and usage](stats_rpc.md) covers `get_session_header`, `get_connection_state`, `get_session_context`, `get_session_messages` and `get_context_tree`. Filter roles before paging through messages. Usage includes the children still on the local roster.
- [Resources, tools and saved sessions](resources_rpc.md) covers `get_resource_snapshot`, `get_system_prompt`, `get_tool_definition`, `get_mcp_connections`, `list_saved_sessions` and `search_session_content`. Inspect the exposed prompt and enabled connections only from a trusted local client.
- [Branch navigation](tree_rpc.md) covers `get_session_tree`, `get_user_messages_for_forking`, `set_session_entry_label`, `navigate_tree` and `abort_branch_summary`. Cancelling a pending summary leaves the current path selected.

### Child lifecycle and settings

Use `get_rlm_children` to find the `id` of a direct child. Send `cancel_rlm_child` with that `childId` to stop it. Missing or settled workers return `cancelled:false`. `delete_rlm_subagent` with the same ID retires a settled worker from the roster. A running worker returns `deleted:false` and `reason:"running"`. This operation never treats a worker name as a task ID.

`get_rlm_max_depth_status` returns `maxDepth` and `source`. `set_rlm_max_depth` takes a nonnegative integer `maxDepth` and optional `global:true`. Check `globalSaved` and `globalError` for the outcome of saving a default. See [delegation settings](subagent-effort.md).

`set_service_tier` accepts a `serviceTier` string for the controller's current provider. Responses and ordinary Chat Completions support `auto`, `default`, `flex`, `scale` and `priority` when the endpoint honors them. Other protocols accept `auto` and `default`. This connection setting appears in `get_state` and is cleared when the controller switches provider. A change emits `service_tier_changed` with the effective tier. Repeating the current tier emits no change event. It does not change global defaults. `reload` reloads workspace resources and MCP, updates the command list and refreshes a previously opened [model catalog](rpc-model-catalog.md).

### Side questions

Use `start_side_question` to ask while the main prompt is running. Wait for the command acknowledgment and then read `side_question_event` frames with `activeSessionId` and `event.{id,question,status,answer}`. Each running event carries the cumulative answer. Terminal statuses are `complete`, `cancelled` and `error`. Failures include `errorMessage`.

```jsonl
{"id":"s1","type":"start_side_question","sideQuestionId":"review","question":"Which test was skipped?","previousTurns":[{"question":"Did the build pass?","answer":"Yes."}]}
{"id":"s2","type":"abort_side_question","sideQuestionId":"review"}
```

The side conversation receives a snapshot of the main history and only the supplied `previousTurns`. It runs without tools. Its answer stays outside the journal and the next main prompt. An abort must match the current question and its optional `clientId`. It returns `data.aborted` without cancelling the main agent. Each connection has one private execution slot shared by side questions and Bash. See also [model catalog requests](rpc-model-catalog.md).

### Messaging and observation

Use real IDs from `list`, `get_state` or `get_rlm_children`. Keep stdin open while receiving events.

```jsonl
{"id":"i","type":"observe","activeSessionId":"RECEIVER"}
{"id":"j","type":"send_message","targetActiveSessionId":"RECEIVER","fromActiveSessionId":"SENDER","message":"Please check the report","deliveryMode":"follow_up"}
{"id":"k","type":"unobserve","activeSessionId":"RECEIVER"}
```

`send_message` uses `rlm.send`. An omitted sender identifies the local client. An explicit sender must be a live workspace root. A root can address a saved peer or send a follow-up to its own child through the parent's task handle. Check the receipt's `id`, `from`, `target`, `deliveryMode`, `deliveryStatus`, `queuedAt` or `deliveredAt`, and optional `wakeError`. Delivery confirms native admission. Pylon stores root messages in the real inbox and wakes the model with a notice to read it. A child follow-up is queued. Use observed events to follow processing.

`observe` and `unobserve` expose Prime-style `{"type":"session_event","activeSessionId":"…","event":{…}}` notifications on this stdio connection. For active roots, the adapter records a cursor, polls the workspace catalog every 300 ms and reads changed `session.trace` snapshots without attaching or changing the peer's launch options. Only new committed entries appear, including turn starts, complete messages, tool execution, errors and turn outcomes. This path has the daemon's trace size limit and does not stream individual tokens. Attached child activity uses native `rlm.child_event` payloads. Changing parents closes child subscriptions. Use the ordinary prompt stream for live token updates.

## Control incoming agent messages

With `rpc --prime --daemon`, use `agent_messages_status`, `agent_messages_pause`, `agent_messages_resume` and `agent_messages_clear`. Pass an exact `activeSessionId` to control a loaded root in the same workspace. With no selector, pause and resume apply to the workspace's loaded roots, status samples the first, and clear targets the attached root.

Pausing rejects new agent mail until resume or daemon restart. It leaves accepted mail and human prompts intact. Clear withdraws unread agent messages and returns their texts in `steering` and `followUp`. Already announced messages with no remaining wake appear in `steering`. Heartbeat and Bash receipts remain. No command recalls text the model has already read. The native equivalent is `rlm.messages` with `action` set to `status`, `pause`, `resume` or `clear` and optional `target`. The response is `rlm.messages_result`.

## Compatibility boundaries

The reference is [Prime 35ca7fa](https://github.com/PrimeIntellect-ai/prime-agent/tree/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618) in `crates/pa-daemon/src/{rpc,scheduled_jobs,protocol.rs,messaging.rs,worker/input.rs}`, `crates/pa-types/src/daemon`, `crates/pa-core/src/{cron,session_engine/session_events.rs}`, `crates/pa-cli/src/print_runtime.rs` and the CLI RPC and print E2E suites.

- This is a local stdio adapter. It does not implement a Prime daemon socket, Prime journal leases, a complete Prime file importer, arbitrary `parentSession`, or Prime background wakeups. Use one active controller per session. Replayed timestamps and model metadata are reconstructed from the current attachment. A Pylon cell ID identifies a tool call. Pylon's native reasoning and tool boundaries determine event granularity.
- Model and thinking changes apply to the current connection. They do not replace the global API configuration or write Prime model-change records. Providers determine which reasoning levels they honor. Switching sessions or models and changing retry settings require an idle turn. Manual compaction starts from idle and remains cancellable.
- Prime mode rejects interactive approvals and cancels questions. Use native RPC to handle approvals, questions, MCP trust, durable goals or reviewed refinement. `refine` requests proposals for a native reviewer. Slash command coverage is limited to the mappings above.
- Without `--daemon`, Prime's in-process schedule and heartbeat reads expose empty lists or a null heartbeat. Mutations and messaging require daemon mode. `observe` reports an unknown child. `unobserve` acknowledges the absence of a subscription.
- The daemon adapter routes all 104 request names in the [pinned worker dispatcher](prime-agent-parity.md#worker-requests). Its attachment tokens and cursor generation belong to the stdio controller. A new controller must use a fresh snapshot. There is no distributed Prime supervisor or peer-worker network.
- [Offline integration tests](../tests/rpc_compatibility.test.ts) start the compiled CLI, a dedicated daemon, real Python cells and loopback mock providers. They exercise both protocols, model discovery and authentication, abort, replay, tools, headless output, native task persistence, message receipts and observation.
