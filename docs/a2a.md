# Pylon A2A server

Run `pylon-agent --mode a2a --a2a-port 0` in the workspace the agent should use. The native CLI starts or connects to the selected local `pylond` and serves the A2A 1.0 JSON-RPC binding over HTTP. Startup prints the bound URL and, when applicable, a token **file path** on stderr. Port 0 asks the OS to choose a free port.

| Flag | Default | Behavior |
| --- | --- | --- |
| `--a2a-host <host>` | `127.0.0.1` | Address or hostname to bind |
| `--a2a-port <port>` | `7800` | TCP port, 0–65535 |
| `--a2a-max-contexts <n>` | `64` | Positive limit on conversations across clients |
| `--a2a-public-url <url>` | URL derived from Host | Advertised HTTP(S) endpoint, normally an HTTPS reverse proxy |
| `--a2a-clients <file>` | One implicit client | JSON object mapping client names to unique nonempty bearer tokens |

Global launch flags such as `--provider` and `--model` go before `--mode a2a`. Use `pylon-agent --no-session --mode a2a --a2a-port 0` for a private daemon. It shares the configured model settings, keeps the session store in a temporary directory and removes that directory on orderly exit.

## Authentication and discovery

Choose one token source. A clients file looks like `{"build":"<first secret>","review":"<second secret>"}`. Keep the file private. For one client set `PYLON_A2A_TOKEN` or the compatible `PRIME_AGENT_A2A_TOKEN`. These variables are removed from the environment passed to a new daemon. Without configured credentials Pylon generates a token and writes `$PYLON_HOME/a2a-token-<port>-<address>` with mode 0600. SIGINT, SIGTERM and daemon disconnect clean up this run's generated file.

`GET /.well-known/agent-card.json` is public and supports ETag validation. All other requests require `Authorization: Bearer <token>`. Requests with an Origin header are rejected. A loopback listener accepts only loopback Host values and the configured public URL authority. The public URL does not enable TLS or add a route. Forward the advertised endpoint to POST / and disable buffering for streams.

Only grant access to trusted clients. The same workspace, files and operating system account are shared. Task visibility and conversation history are scoped to a client. The service applies the daemon's normal policy, rejects interactive approvals and cancels interactive questions. It sends literal prompts, including leading `!`.

## Call the agent

Set `A2A_URL` to the printed loopback URL and `A2A_TOKEN_FILE` to the printed token path. This example reads the token from the file without putting it in curl's argument list.

```sh
printf 'Authorization: Bearer %s\n' "$(cat "$A2A_TOKEN_FILE")" |
  curl -NsS -H @- -H 'A2A-Version: 1.0' -H 'Content-Type: application/json' \
    --data '{"jsonrpc":"2.0","id":1,"method":"SendStreamingMessage","params":{"message":{"messageId":"msg-1","role":"ROLE_USER","contextId":"review","parts":[{"text":"Summarize this project."}]}}}' \
    "$A2A_URL/"
```

Use version 1.0 in the header or `?A2A-Version=1.0`. The request body limit is 4 MiB. Send one JSON-RPC 2.0 request with an id. Text parts are joined with newlines. The output mode is `text/markdown`.

| Method | Parameters and result |
| --- | --- |
| `SendMessage` | Returns `result.task` after completion. Set `params.configuration.returnImmediately` for an immediate snapshot. Configuration also accepts `historyLength` and `acceptedOutputModes`. |
| `SendStreamingMessage` | Sends an initial task, live status and artifact updates, then terminal status via SSE. |
| `GetTask` | Pass `{"id":"<task id>"}` and optional `historyLength`. Returns the task directly in `result`. |
| `SubscribeToTask` | Same query as GetTask. Streams the current snapshot and all later changes for a live task. |
| `ListTasks` | Supports `contextId`, `status`, inclusive `statusTimestampAfter`, `historyLength`, `includeArtifacts`, `pageSize` (1–100, default 50) and `pageToken`. Returns newest updates first with `totalSize` and `nextPageToken`. |
| `CancelTask` | Pass the task id. A queued task is canceled immediately. An active task waits for daemon stop and background work settlement. Stop failures return a failed task. |

Read each SSE `data:` value as one JSON-RPC response. Apply `artifactUpdate.append` to the named artifact. The final `lastChunk: true` replaces tentative text with the complete reply. Only terminal status confirms the outcome. Disconnecting does not cancel work. After a stream error or a missing terminal event, query GetTask. Subscribers that lag by over 1024 frames receive a JSON-RPC error.

## Task lifetime and limits

Each pair of client and contextId maps to a new local session UUID. Omit contextId to generate one. Send follow-ups using the same contextId and a new messageId. Each message starts a distinct task. Sending into a taskId is unsupported. One context runs in order while different contexts can execute concurrently. The server drops its attachment between turns. Pylon keeps the mapped sessions resident, so the context limit applies for the life of this server. Restarting loses the mapping and task table. Local session journals follow Pylon's normal persistence rules. Session selection through resume, continue or fork is incompatible with this mode.

Tasks progress from `TASK_STATE_SUBMITTED` to `TASK_STATE_WORKING` and then `TASK_STATE_COMPLETED`, `TASK_STATE_FAILED` or `TASK_STATE_CANCELED`. Provider and daemon turn failures appear in `status.message`. The adapter waits for the turn outcome, release of the turn slot and the daemon's background task list. Pylon lacks Prime's admission ids and dedicated quiescence command. A separate local turn already running on the same session can cause a busy failure. A2A does not synthesize additional child-notice turns.

The table accepts up to 512 live tasks, 32 queued per context and 64 MiB of serialized live user messages. The last 256 terminal tasks remain queryable within a separate 64 MiB request budget. Admission refusals use `-32603` with a reason. Unknown or foreign tasks return `-32001`, terminal cancellation `-32002`, unsupported push notifications `-32003`, unsupported operations `-32004`, incompatible media `-32005` and unsupported versions `-32009`. Invalid parameters return `-32602` with field violations.

The reference implementation is [Prime's A2A server at 35ca7fa](https://github.com/PrimeIntellect-ai/prime-agent/tree/35ca7fa9306b22c0d4c850a8c55c55edbd1fd618/crates/pa-daemon/src/a2a). The integration tests in `tests/a2a.test.ts` use a dedicated daemon, temporary home and loopback model.
