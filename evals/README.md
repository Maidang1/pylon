# Local agent evaluations

Run from the repository root with the repo's Bun dev dependencies, Git, Python 3.12 and the native binaries from `bun run build:zig`. The Zig task requires Zig 0.17.1. The runner uses POSIX process groups and temporary directories under `/tmp`.

## Offline checks

```sh
bun run evals --list
bun run evals:smoke
bun test tests/agent_evals.test.ts
```

Smoke uses a real `pylon-agent rpc`, a private daemon, the Python worker and a loopback Responses SSE server. The server requests one `edit.replace` call, waits for its matching tool output and returns a completion claim. The verifier checks the resulting TypeScript. It ignores live provider settings and needs permission to bind a local TCP port and Unix socket. It measures integration only. The test file also checks the original failing fixtures, working solutions, state isolation, scoring, timeout and a local stand-in for Codex JSONL. It never needs model credentials.

## Live runs

Only `--agent` selects live inference. These commands can incur charges. Export credentials in your environment before running. Pylon needs `OPENAI_API_KEY`, optionally `OPENAI_BASE_URL` (Responses API root including `/v1`) and `OPENAI_MODEL`. Override the native launcher with `PYLON_CLI_BINARY`. The optional Codex comparison needs a local `codex exec` supporting `--json --ephemeral --ignore-user-config` and `CODEX_API_KEY`. Set `CODEX_BASE_URL` only to intentionally send the Codex eval key to an alternative Responses endpoint. Use `CODEX_MODEL` or specify the model explicitly for reproducible comparisons. Each agent gets a fresh home without the user's saved login, skills or project configuration.

```sh
bun evals/run.ts --agent pylon --task typescript-fix
bun evals/run.ts --agent codex --task react-frontend --task zig
bun evals/run.ts --agent both --repeat 3 --timeout-ms 300000 \
  --pylon-model "$OPENAI_MODEL" --codex-model "$CODEX_MODEL" --out evals/out/comparison-01
```

Omit `--task` to run the whole batch. The last example schedules 36 independent attempts. Each attempt can use multiple model requests. Runs are serial, with Pylon first in each pair. The agent timeout defaults to 300 seconds or 30 seconds for smoke. Each verifier command has a separate 60 second limit. The runner stops the agent process group on timeout and shuts down its private Pylon daemon after a turn.

Pylon uses `auto_edit` with its workspace sandbox. Live runs require a working sandbox and reject pending approvals. Smoke can approve only the exact scripted cell on CI machines without a sandbox. Codex uses workspace-write and no interactive approvals. **Use a disposable machine or container for untrusted models.** The verifier runs model-edited source as local code in a fresh directory with a reduced environment. Directory isolation does not restrict the verifier's OS permissions.

## Tasks and scoring

The runner initializes a new temporary Git repository for each trial and agent. The index holds the baseline with no commits. It then applies the same simulated unstaged and untracked user work. Compare the SHA-256 `fixture` fields for identical initial indexes and file contents. The same task prompt and public tests go to each agent. Hidden tests are materialized after the turn in separate verifier directories. Changes to the index, protected files or preserved user line, missing files and unexpected files fail integrity checks. The temporary directories are removed after verification.

| Task | Acceptance checks |
| --- | --- |
| typescript-fix | Strict TypeScript and runtime tests for explicit zero, nullish fallback and overrides |
| react-frontend | Button semantics, labels, busy state and handler behavior on repeated renders and clicks. A test JSX runtime inspects the pure React component's elements without a browser or React install |
| zig | Native Zig tests for byte ranges at EOF and near maximum usize |
| multi-file-refactor | Typed shared normalizer, existing behavior and both consumers using the shared implementation via a substituted export |
| long-context | Latest active entry across 3,200 records plus a separate release adjustment. Measures retrieval from files, with no requirement to load every record into model context |
| preserve-user-changes | Trim and fallback behavior, exact user greeting line in the edited file, unrelated dirty file, untracked draft and unchanged index |

A pass requires exit code zero, a completed turn and all checks passing. The last line of the final message declares `RESULT: DONE` or `RESULT: BLOCKED`. A completed turn claiming DONE that fails verification counts as a false completion. Missing markers, unfinished turns and verifier timeouts are unassessed. The claim does not decide whether the code works.

## Reading results

After every attempt the runner updates `results.json` and `report.md` under `evals/out/<timestamp>/` or a **new** directory specified by `--out`. Exit codes are 0 for all passed, 1 for failed attempts and 2 for setup or runner errors. JSON includes per-agent summaries, per-attempt check diagnostics, final answer excerpts, outcome and timing. Treat these as private model output.

- `wallMs` measures agent startup through shutdown, excluding fixture creation and verification.
- Usage comes from Pylon cumulative `llm.usage` or Codex `turn.completed.usage`. Cached tokens are shown separately. Model steps come from Pylon `turn.outcome`. USD is included only when explicitly emitted. Missing telemetry is `null` in JSON and — in Markdown. The runner never estimates prices or assigns token usage to the scripted responses.
- Pylon tool calls count started Python cells. `hostTools` breaks out nested SDK calls separately. Codex tools count completed command, file change, search, collaboration, dynamic tool and MCP items. These units differ. `repeatedCalls` counts exact repeats after the first occurrence within an attempt, among calls with comparable code, command, query or serialized MCP arguments. A file path alone cannot establish a repeat.
