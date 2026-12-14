# Usage telemetry and trace sharing

Both channels start **off** and have no built-in destination. Pylon sends nothing to Prime. Local trace browsing, `/traces preview` and cost accounting work without a collector.

## Choose a destination

Add either section to the existing `$PYLON_HOME/config.json`. The example assumes your own collector is listening on the loopback interface.

```json
{
  "telemetry": { "endpoint": "http://127.0.0.1:8787/usage" },
  "traces": { "endpoint": "http://127.0.0.1:8787/traces" }
}
```

Each URL is a complete POST destination. Pylon accepts HTTPS and loopback HTTP. Credentials in the URL, query strings, fragments and redirects are rejected. `PYLON_TELEMETRY_URL` and `PYLON_TRACES_URL` override the corresponding endpoint for that process. A running daemon retains its startup environment. Prefer the home config for live changes.

A URL or an `enabled: true` setting alone never grants consent. Each `on` authorizes the exact URL for that channel across this Pylon home. Changing the destination requires new consent for the new URL. Check the configured URL before enabling. Status shows the host only.

## Controls

| TUI | Native CLI | Effect |
| --- | --- | --- |
| `/telemetry` or `/telemetry status` | `pylon-agent telemetry status` | Inspect consent, overrides and last delivery |
| `/telemetry on` or `off` | `pylon-agent telemetry on` or `off` | Allow or stop anonymous turn counts |
| `/traces` or `/traces status` | `pylon-agent traces status` | Show trace consent, saved token availability and last delivery |
| `/traces login` | `pylon-agent traces login` | Save the process's dedicated `PYLON_TRACES_TOKEN` for the configured URL |
| `/traces on` or `off` | `pylon-agent traces on` or `off` | Allow or stop both automatic and manual metadata uploads |
| `/traces preview` | | Open local findings and steps. Press `v` for the current branch upload JSON, `p` for local steps, `r` to refresh |
| `/traces upload` or `upload-current` | | Send the attached root session's current branch, including earlier turns |
| `/traces upload-all` | | Send the current branch of each unarchived root session in this workspace. Reports accepted, failed and empty counts |

Login stores a token locally without contacting the collector or enabling uploads. Prefer setting the variable only for the CLI login process. Never paste a token into a prompt. Only trace requests to the matching URL use `Authorization: Bearer`. Telemetry never uses a credential. A collector can also accept unauthenticated requests. A successful login message confirms storage only. Check the HTTP status after a delivery.

`off` removes consent immediately. Already-started requests may finish. Pending work checks consent again before sending. Disabling and enabling during a turn invalidates the old permission. No automatic catch-up or retries occur. Manual sharing reads the branch at the time of upload, so refresh the preview if the session has changed.

## Privacy and collector contract

- Telemetry posts one JSON object per opted-in model loop, including child loops. Fields are `schema` (1), `kind` (`turn`), `outcome`, `child`, `duration_ms`, `model_steps`, `requests`, `input_tokens`, `output_tokens`, `cache_read_tokens` and `cache_creation_tokens`. Counts are per loop, excluding descendant usage. Unreported token counts contribute zero.
- Automatic traces cover newly completed model loops in persistent root sessions. Manual traces include the selected branch's earlier history. The JSON envelope has `schema` (1), `kind` (`trace`), `scope` (`turn` or `branch`) and ordered `steps`. Each step has a fixed kind such as `assistant`, `usage`, `python` or `outcome`. Optional fields are input/output counts, duration, tool success, model step count and a fixed completion outcome. The local journal export used for projection is limited to 20 MiB. Empty traces and temporary sessions cannot be manually shared.
- Neither body contains prompts, replies, code, arguments, tool output, error text, model names, paths, session IDs, installation IDs, prices or credentials. The collector can still observe network metadata such as source IP and timing. An authenticated trace collector can associate requests with the token.
- Delivery uses curl with a five-second timeout, no curlrc, redirects or proxies. Only HTTP 2xx counts as accepted. Response bodies are discarded. The last receipt records the URL hash, local timestamp, success flag and HTTP code when available. Acceptance does not establish downstream retention or deletion.

Set `DO_NOT_TRACK=1`, `PI_OFFLINE=1` or `PYLON_OFFLINE=1` to block both channels in a process. `PYLON_TELEMETRY=0` and `PYLON_TRACES=0` block them independently. A section with `"enabled": false` in the home config or the workspace's `.pylon/settings.json` also blocks that channel. A project cannot choose a collector or grant consent. An unreadable or malformed configuration blocks delivery.

Consent and receipts live in `$PYLON_HOME/{telemetry,traces}.{consent,last}.json`. The optional bearer token is stored in plaintext in `$PYLON_HOME/traces.credential.json`. These files use owner-only mode 0600. Turning off does not erase past receipts or the saved token. Delete the credential file to forget the token and revoke it at your collector if necessary.

The daemon receives `telemetry.control` with `channel` and `action` and answers only the requesting client with `telemetry.result` containing those fields, `ok` and `message`. The wire spelling for the batch action is `upload_all`. The local preview continues to use `session.trace`. No endpoints or credentials cross the control protocol.
