# Autonomous prompts

Give Pylon a task and the shell checks that prove it is done. In the terminal UI, the settings apply to each ordinary prompt in this session. For a single headless run, use `exec`, `-p` or `--mode json`.

```sh
pylon-agent --autonomous-gate 'test -s result.json' \
  --autonomous-gate 'python -m json.tool result.json >/dev/null' \
  "Create result.json with the requested summary"

pylon-agent --mode json -p --autonomous-gate 'python -m unittest discover' \
  --autonomous-gate-retries 2 --autonomous-max-turns 20 "Fix the failing tests"
```

Any autonomous option enables the loop. Quote each gate as one shell argument. Use `--` before a literal task that starts with a command or option. In the UI, `/autonomous on` enables the defaults, `/autonomous status` shows the current configuration and last result, and `/autonomous off` turns it off and interrupts the current autonomous prompt. Switching sessions clears these settings. Each new prompt starts fresh counters.

| Option | Default | What it controls |
| --- | ---: | --- |
| `--autonomous` | off | Continue a single task on the same transcript |
| `--autonomous-gate COMMAND` | none | Repeat for each check, in order |
| `--autonomous-gate-retries N` | 3 | Additional attempts per failing gate |
| `--autonomous-gate-timeout-ms N` | 300000 | Process timeout per check |
| `--autonomous-max-continuations N` | 3 | Extra prompts after the initial request |
| `--autonomous-max-turns N` | 12 | Assistant messages including tool calls |
| `--autonomous-max-tokens N` | 80000 | Input plus output, excluding cache reads |
| `--autonomous-timeout-ms N` | 1800000 | Elapsed budget for the whole prompt |

All numeric options require positive integers. Elapsed time is checked at model steps and answer boundaries. An in-flight HTTP request can finish after the deadline. Gates have their own process timeout. An interrupt cancels a running gate and its process group.

## How a run ends

Once the model gives an answer and inline agents settle, Pylon runs the gates in the workspace under the session's shell permissions. Leave plan mode before using gates. Only supply commands you trust. The first failure stops the sequence. The next model request includes the failed command and its diagnostic output. After the repair Pylon checks again from the first gate. When a Git snapshot proves the workspace has stayed unchanged since that failure, Pylon skips that failing command and charges the retry. Outside Git it runs the command again.

All gates passing at an answer boundary succeeds even when that answer consumes the last available turn. If you omit gates, the model gets generic continuation prompts until it hits a limit. **Without a passing verifier, headless execution exits with status 1.** A failed run still prints its last available answer in text mode and reports the reason on stderr. An output file requested with `-o` is written only on success.

Use `--goal` or `goal` separately for a persistent objective. The existing `autonomous` goal command and goal-oriented slash commands remain available. The single-check `--gate` option cannot be combined with an autonomous prompt.

## Protocol

A compatible daemon advertises `turn_autonomous` in `session.snapshot`. Send an ordinary root `prompt.submit` with a literal message and an optional `autonomous` object. Omitted fields take the defaults above.

```json
{"text":"Fix the tests","literal":true,"autonomous":{"gates":["python -m unittest"],"max_turns":15,"gate_retries":2}}
```

The other keys are `gate_timeout_ms`, `max_continuations`, `max_tokens` and `timeout_ms`. Continuations appear as user messages in the same turn. Inspect `turn.outcome.payload.autonomous` in the JSON event stream for `reason`, `turns_used`, `continuations_used`, `tokens_used`, `elapsed_ms`, `gates` and `limits`. Common reasons include `gatePassed`, `gateRetryExhausted`, `maxContinuations`, `maxTurns`, `maxTokens` and `timeoutMs`. A client can interrupt with `stream.interrupt`.
