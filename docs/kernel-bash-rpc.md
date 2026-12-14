# Kernel Bash RPC

In the TUI, open `/shells` or press `b` in `/tasks`. The panel shows the command, PID, elapsed time and status. A foreground command can exit while another process in its group is still running.

| Key | Action |
| --- | --- |
| ↑ / ↓ | Select a process group |
| Enter / m | Read the latest 50 or 200 output lines |
| PgUp / PgDn | Scroll through the output |
| r | Refresh the job list |
| k then y | Stop the selected running group |
| Esc | Cancel the stop or close the panel |

## Controller requests

Use `pylon-agent rpc --prime --daemon --session <session-id>` to control
`rlm.bash` handles in the selected session's live PTC worker. Attach before
starting a long cell. The Prime session selector can reject a new attachment
while the session is busy. An attached controller can poll during execution.

| Prime command | Request fields | Response `data` |
| --- | --- | --- |
| `list_kernel_bash` | none | `{"activities":[...]}` |
| `tail_kernel_bash` | `activityId`, optional integer `lines` from 1 to 200, default 50 | `{"id":"…","tail":"…"}` |
| `kill_kernel_bash` | `activityId` | `{"id":"…","killed":true}` |

The response envelope echoes the caller's request ID. Copy the opaque
`activities[].id` into `activityId`. A PID is display metadata only.
For example, a list row for a running process could look like this.

```json
{"id":"da12334d4722416e807524a045693817","command":"sleep 30","pid":8123,"startedAt":"2026-12-14T02:00:00+00:00","durationMs":248,"status":"running","exitCode":null,"persistent":false}
```

- `status` remains `running` until the process group is reaped. A foreground
  result can already supply `exitCode` and `durationMs` while background
  children are still running. Use `status` to decide whether to offer Stop.
- Tail reads merged stdout and stderr without consuming a result or withdrawing
  a completion notice. Stop uses the SDK's normal group termination and grace
  period. `killed: true` acknowledges the stop request. Poll for `finished`.
  Stopping a retained finished handle returns `killed: false`.
- The worker retains all live handles and the latest 64 completions. It caps
  commands at 512 characters and serialized list and tail replies at 16 KiB.
  Lists omit oldest finished rows first, then oldest running rows if necessary.
  Tail keeps the newest text. Poll again for updates.
- The registry belongs to the live worker. A restart invalidates activity IDs.
  Persistent jobs are visible again when the SDK recovers them through
  `rlm.persistent_shells()` or the next `rlm.bash()` call. Detached jobs outside
  that registry, interactive `sh.start`, user Bash and scheduler jobs are separate.

## Native daemon and TUI

Send one NDJSON command on the attached connection. Replace the ID with one
from that session's list.

```json
{"type":"kernel.bash","payload":{"action":"list"}}
{"type":"kernel.bash","payload":{"action":"tail","activity_id":"da12334d4722416e807524a045693817","lines":50}}
{"type":"kernel.bash","payload":{"action":"kill","activity_id":"da12334d4722416e807524a045693817"}}
{"type":"kernel.bash","payload":{"action":"count"}}
```

The direct `kernel.bash_result` frame has `seq: 0`, the attached `session_id`,
and a payload with `action` and one of `activities`, `tail`, `killed`, or `count`.
Tail and kill echo `activity_id`. Ignore the worker's internal `type` and `id`.
Unknown IDs and SDK errors return `payload.error`. A missing attachment,
unavailable kernel or expired three-second wait produces a direct `error`
frame with `payload.message`. A cold worker returns zero for count only.
`kernel_bash.zig.liveCount(b)` reads the full live count for headless completion
independently of list truncation.

The daemon sends `bash_activity` directly to the worker's RPC reader. It never
starts a worker, submits a prompt, or evaluates Python to implement a control.
Existing unconsumed Bash completions can still trigger the usual inbox wake.
