# Local service health and incident reports

Run these commands from the same environment as the client. They use `PYLON_HOME` (default `~/.pylon`). Inspection opens existing Unix sockets directly. It never calls the launcher that starts or replaces a daemon.

```sh
pylon-agent status --json
pylon-agent doctor
pylon-agent doctor --fix --json
pylon-agent incident --since 2026-09-10T20:00 --until 2026-09-11T04:20+08:00 --session 2339fb
pylon-agent --daemon-socket /tmp/my-pylon.sock shutdown --force --json
```

## Selecting a service

An explicit `--daemon-socket PATH` or `PYLON_SOCK` selects just that endpoint, including when the path equals the default. Otherwise the command inspects `pylond.sock` and other Pylon sockets in the same home. It recognizes `pylond-*.sock`, `pylond.*.sock` and other `.sock` files with a matching live pylond PID file. It does not scan unrelated homes or the system process list. The selected primary endpoint is marked with `*` and protected from idle cleanup.

- `status [--json]` lists services. `doctor --json` gives the same array. An empty array means no services found.
- Plain `doctor` also runs the existing installation check with a temporary home, Python and a private daemon.
- `daemon status [--json]` keeps the original single-socket health probe and exits 1 if unreachable. `daemon logs [--lines N]` and `daemon restart` retain their existing behavior.
- Use `session status [ID] [--json]` for a conversation. The `status ID` shorthand still works.

Each service row includes `socketPath`, `isDefault`, `status`, `pid`, `pidSource`, `executablePath`, `uptimeSeconds`, `protocolVersion`, `sessionCount` and `detail`. Missing measurements are null. The PID comes from the Unix socket peer. The process name and uptime come from `ps`. Session counts include loaded and saved root sessions across workspaces, including archived ones. A saved conversation therefore protects a secondary service from idle cleanup.

`current` means the daemon answered the session catalog probe with a supported protocol. `stale` indicates an older or incompatible protocol or a daemon binary newer than the PID marker. Pylon has no build ID handshake. `unreachable` covers unavailable replies and unsafe file types. `orphan-file` means the socket refused connection or is absent and no live PID was found.

## Cleanup and shutdown

`doctor --fix [--json]` removes confirmed orphan socket/PID files and stops verified idle secondary services. It reports `reaped` and `skipped`. It never removes session data. `shutdown [--force] [--json]` targets all selected services, including those with active work. Plain shutdown prompts on a terminal. With services present, unattended or JSON shutdown requires `--force`. The JSON result contains `stopped` and `failed`. Shutdown exits 1 on any failure. Action rows have `socketPath` and `action`, skipped or failed rows have `socketPath` and `reason`.

Pylond handles SIGTERM for orderly shutdown. The command checks the socket peer PID against the PID file and process name before signaling. Only `--force` permits escalation to SIGKILL after five seconds and another identity check. An unverifiable PID is left alone. Peer PID verification is implemented on macOS and Linux. Cleanup rechecks the endpoint before unlinking, skips symlinks and leaves regular files at the socket path alone.

## Incident timeline

`incident [--since TIME] [--until TIME] [--session PREFIX]` reads local files only. The default window is the last 24 hours. Bounds include both endpoints. Use an ISO date, date-time with optional offset, or today's `HH:MM` in UTC. Unqualified times are UTC. Session filters match ID, worker ID or name prefixes when available.

The command reads `logs/agent.jsonl.old` and `logs/agent.jsonl` under the Pylon home, then falls back to `PYLON_DAEMON_LOG` or `pylond.log`, then the newest `logs/*.<8 hex digits>.log`. If no usable daemon records exist, it reads timestamped operational events in `sessions/*.jsonl`. Pylon normally discards detached daemon stderr. Missing timestamps cannot be reconstructed. The report names its source and counts unreadable records.

The report groups repeated supervisor events, session anomalies and recovery messages. It highlights at least two command timeouts in 30 minutes, three warnings/errors in ten minutes, and session gaps of ten minutes or more. A gap means no relevant records were logged. Native sessions provide turn outcomes, recorded errors and kernel restarts. Prime-specific worker and recovery records are available only in logs that actually contain them. The command excludes prompt and reply events. Diagnostic text may still contain sensitive information, so review it before sharing.

The reference is [Prime's host commands at 35ca7fa](https://github.com/PrimeIntellect-ai/prime-agent/tree/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-cli/src). See `tests/host_management.test.ts` for isolated service and log fixtures.
