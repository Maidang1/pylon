# Heartbeats

Use a heartbeat to revisit a task in an existing root session. The daemon runs it even if you detach the terminal. The first check comes after one interval or at the next matching UTC minute. The default is five minutes.

## Create and control a heartbeat

In the TUI, setting `/heartbeat` again replaces only the current session's default reminder. Pause, resume or clear it without looking up an ID. Pass a job ID to act on a specific entry. Both `stop` and `clear` remove the current reminder.

```text
/heartbeat --steer 10m Check whether the build finished
/heartbeat --every 30m --follow-up Summarize open review comments
/heartbeat --every="15 m" Check the build --deliver=follow-up
/heartbeat --every "0 9 * * 1" --steer Review the Monday backlog
/heartbeat status
/heartbeat list
/heartbeat pause
/heartbeat resume
/heartbeat clear
```

The CLI takes a session ID or `latest` and can create multiple independent reminders. Supply the job ID to manage a specific one. With no ID the daemon picks the TUI default or, if none is set, the single user heartbeat. If several independent jobs exist it asks for an ID. It never picks an agent heartbeat by default.

```sh
pylon-agent heartbeat latest --steer 10m "Check whether the build finished"
pylon-agent heartbeat latest --follow-up every 30m "Summarize open review comments"
pylon-agent heartbeat --json latest list
pylon-agent heartbeat latest pause JOB_ID
pylon-agent heartbeat latest resume JOB_ID
pylon-agent heartbeat latest stop JOB_ID
```

In the terminal, submit `/heartbeat` or `/heartbeat status` to see the default reminder, next run, delivery mode and run count. If no default exists, the terminal shows a single independent user heartbeat or asks you to select an ID. `/heartbeat list` shows all schedules for the current session.

Intervals accept seconds or a suffix such as `30s`, `5m`, `2h` or `1d`. Use `each`, `every`, `--every` or `--every=` for explicit intervals. The TUI requires at least ten seconds. A delivery flag can precede or follow the interval or follow the instruction. Both `--follow_up` and `--deliver follow_up` work. Pylon rejects duplicate delivery flags. Use `--` before literal prompt text, for example `/heartbeat 5m -- Explain --follow-up`.

## Schedule a separate prompt with /cron

```text
/cron in 20m -- Check the latest CI result
/cron each 2 hours -- Review the queue
/cron at 2099-01-01T09:00:00Z -- Prepare the release
/cron add @daily -- Summarize yesterday's changes
/cron "0 9 1-7 * 1" -- Review on the first Monday
/cron list
/cron pause JOB_ID
/cron resume JOB_ID
/cron cancel JOB_ID
```

Each creation adds an independent idle-only schedule. Bare `/cron` lists the current session's tasks. Use `--` to mark the end of the entire expression, especially when the instruction starts with a time. One-shot delays use minutes, hours or days. ISO times without an offset use UTC. Recurring intervals require a unit and at least ten seconds.

The aliases `@hourly`, `@daily`, `@weekly` (Sunday) and `@monthly` expand to five UTC fields. In `/cron` and calendar heartbeats, the month day and weekday must both match. The search starts at the next whole minute and covers 366 days. Invalid expressions leave the previous heartbeat intact. Existing `/schedule cron` entries retain Unix-style matching when both day fields are restricted. Use `/heartbeat --every "@daily" ...` for a calendar check that can steer an ongoing turn.

## Manage heartbeats across sessions

Use `/heartbeats` to inspect heartbeat jobs across the daemon's workspaces. Each row identifies the owning root session, workspace and job. Pausing, resuming or deleting a row leaves your current session and workspace selected. Detached sessions remain manageable after a daemon restart. Archiving a session does not disable its jobs, so its heartbeats remain visible here.

Use Up and Down to select a row. Enter or Right opens the detail view. Select Pause, Resume or Stop and press Enter. Confirm a stop with `y`. Left returns to the list. Esc or Ctrl+C closes the view or dismisses a pending confirmation. The shortcuts `p`, `s` then `y`, and `r` still toggle, stop and refresh. Selection follows the session and job IDs across a refresh. Bind navigation with `app.modal.open`, `app.modal.back` and `tui.select.*`. Details include the raw expression beside its interpretation, the owner, next local time and run history.

Only recurring jobs with an explicit delivery mode appear. Use `/schedule` in the owning session for ordinary schedules, loops and older intervals saved without a delivery mode.

The [Python SDK](session-controls.md) uses `rlm_heartbeat` to manage agent-created reminders. The TUI shows the owner. A model can update or delete its own jobs and cannot change a user-created heartbeat. While one heartbeat is running, another due heartbeat waits for the next idle boundary.

## When a heartbeat is due

| Mode | During a model turn | When idle |
| --- | --- | --- |
| `--steer` (default) | The current turn reads the instruction between complete model steps, after tool results have been recorded. A provisional final answer can trigger one more step. | Starts a scheduled turn in the same session. |
| `--follow-up` | The instruction stays due until the session is free. | Starts a scheduled turn in the same session. |

Pending human input has priority. During standalone shell execution or compaction, a due heartbeat waits. The scheduler coalesces missed intervals into one delivery per job. A steered heartbeat re-arms after the session becomes idle, so even a slow model response cannot cause that job to keep extending its own turn.

Pause or stop withdraws an undelivered check. If the heartbeat started its own turn, either action also interrupts that turn. An instruction already added to another turn stays in its history and that turn continues. Resume waits a fresh interval or the next UTC match, skipping missed checks. Interrupting a turn with Esc pauses running and already due heartbeats to prevent an immediate wake. Future checks remain scheduled.

The daemon records each claim before delivery. If it stops with a claim in progress, restart leaves that job paused for inspection. Check the session before resuming. A claim alone does not prove that the model completed the work.

## Protocol and compatibility

In [Prime daemon RPC](rpc-compatibility.md), `set_heartbeat` accepts an interval, a five-field UTC cron expression or a calendar alias. `get_heartbeat` returns a `schedule` with kind `interval` or `cron`. Use `update_heartbeat` to pause, resume or clear the current setting. Replacing a paused heartbeat without a new delivery mode preserves its previous mode.

```jsonl
{"id":"weekly","type":"set_heartbeat","schedule":"15 9 * * 1","deliveryMode":"follow_up","prompt":"Review this week's changes"}
{"id":"pause","type":"update_heartbeat","action":"pause"}
```

Use the existing `schedule.add` command with a positive `every_seconds` and `delivery_mode` set to `steer` or `follow_up`. The daemon returns the mode in schedule state and persists it in the session's `long-tasks.json`.

```json
{"type":"schedule.add","payload":{"prompt":"Check CI","every_seconds":300,"delivery_mode":"steer","request_id":"hb-1"}}
```

For calendar heartbeats, send a five-field `cron` instead of `every_seconds`. For a regular calendar job, the TUI sends `prime_cron: true` with `/cron`. The flag persists across restarts. Loops and one-shot jobs reject heartbeat delivery modes. The native interval protocol continues to accept positive intervals for older clients.

Restart an older daemon before creating heartbeats. Older versions can ignore the new field and create an ordinary interval schedule. Verify `delivery_mode` with the JSON list command.

### Global list and management requests

Both commands work before attaching a session. Send the exact `session_id` and `id` from a row when managing it. The three actions are `pause`, `resume` and `stop`. Stop removes the job.

```json
{"type":"heartbeat.list","payload":{}}
{"type":"heartbeat.manage","payload":{"session_id":"build","id":"job1","action":"pause"}}
```

Each successful command returns the full current list to the requesting client, with sequence zero and the session ID inside each row. The daemon reads the list on demand. Clients can request a fresh snapshot after changes made elsewhere.

```json
{"type":"heartbeat.list_result","version":1,"seq":0,"payload":{"heartbeats":[{"session_id":"build","title":"Build checks","workspace":"/work/app","id":"job1","status":"paused","prompt":"Check CI","agent_owned":false,"label":null,"delivery_mode":"steer","every_seconds":300,"next_at_ms":null,"reason":"Paused by user"}]}}
```

The target session's subscribers also receive the usual `long_tasks.state` after a change. An unknown session, mismatched job ID, ordinary schedule or invalid action produces an `error` reply and leaves the job unchanged. A failed read returns an error so clients can keep their previous list.

## Source comparison

The fixed Rust TUI registers the plural management view in `crates/pa-tui/src/session_ui/commands.rs`. Its detail actions and schedule labels live in `heartbeats_picker.rs` and `heartbeats_picker/schedule.rs`. Pylon exposes the core scheduling forms directly through `/heartbeat` and `/cron`. See `tests/heartbeat_controls.test.ts` for terminal and restart coverage and `tests/long_tasks.test.ts` for streaming, idle, cancellation and missed runs.

Prime Agent at [35ca7fa](https://github.com/PrimeIntellect-ai/prime-agent/tree/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618) defines the defaults, command grammar and deferral rules in [cron/mod.rs](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/cron/mod.rs#L282-L350). Its [heartbeat store](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/cron/store/heartbeat.rs#L62-L133) replaces a session's previous heartbeat. Pylon replaces the TUI default and preserves independently scheduled checks. Prime's [daemon dispatch](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/scheduled_jobs.rs#L113-L252) coalesces waiting fires and chooses a delivery lane. Pylon keeps the pending check in the schedule until a model step or idle worker can claim it.

Prime's [scheduling catalog](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/scheduling_catalog.rs#L444-L663) combines live and passive sessions. Its [management operation](https://github.com/PrimeIntellect-ai/prime-agent/blob/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-core/src/cron/store/heartbeat.rs#L247-L317) checks the owning session, job ID and job kind. Pylon restores roots with saved tasks at startup and reads each root under its task lock. A successful management response includes all rows so the client can refresh in one request.
