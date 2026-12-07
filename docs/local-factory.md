# Local Factory machines

A Pylon session can run an agent workflow from a directory containing Prime's format-1 `machine.toml`. The parent Python cell schedules ordinary RLM children under the session's current policy. State inputs and emitted outputs stay in the local daemon.

## Run from the terminal

```sh
pylon-agent factory validate ./review
pylon-agent factory validate ./review --params '{"topic":"session undo"}' --json
pylon-agent factory run ./review --params '{"topic":"session undo"}'
```

`validate` reads the manifest, prompts and declarations offline using the packaged Python validator. Pass `--params` to check actual bindings; omitting it lists required parameters. `run` creates a fresh local daemon session, invokes the same Factory SDK as the REPL, and prints its session ID on stderr. The path can point to the directory or directly to its `machine.toml`.

In a terminal, each pending approval shows the requested action and accepts a single `y` or `yes`. With stdin or stderr redirected, pending approvals are rejected. Machine paths and parameter strings are sent as data. Factory CLI workers start in Python isolated mode; the runner accepts agent states and rejects project Python nodes during validation.

Add `--json` to print the full plan or run report on stdout. A run report includes `session_id` and any child task IDs. The command exits with 0 for a completed run, 1 for validation errors, failures or budget stops, and 130 on Ctrl-C. You can reopen the root with `pylon-agent resume SESSION_ID`.

## Run from the Python REPL

Given `review/machine.toml` and the two prompt files below, enter this in the parent REPL.

```python
plan = rlm.factory.validate("review")
print(plan["dependencies"], plan["limits"])
run = await rlm.factory.run("review", params={"topic": "session undo"})
print(run["status"], run["states"]["review"].get("result"))
```

Both calls also accept the path to `machine.toml`. Relative paths start at the kernel's working directory. Pass `params={...}` to `validate` to check the same parameter bindings as `run`. A validation error raises `MachineError` before the first spawn.

```toml
format = 1
name = "review"
version = 1
description = "Find the files for a review and inspect them"

[params]
topic = { type = "text" }

[run]
budget = "5m"
max_parallel = 2
max_children = 2
max_transitions = 1

[states.locate]
entry = true
agent = { prompt = "prompts/locate.md" }
outputs = { paths = "json" }
next = "review"

[states.review]
agent = { prompt = "prompts/review.md" }
inputs = { paths = "locate.paths" }
```

In `prompts/locate.md`, ask the child to find relevant workspace files and return their paths.

```markdown
Find the files implementing {{topic}}. Call await rlm.factory.emit(paths=paths)
with a list of workspace-relative paths.
```

In `prompts/review.md`, use the bound output.

```markdown
Review {{paths}} for correctness issues in {{topic}}. Report each issue with
its file and an explanation.
```

## Supported format

| Declaration | Local behavior |
| --- | --- |
| Header | `format = 1`, lowercase `name`, positive integer `version` and nonempty `description` are required. `author` is optional. |
| `[params]` | Each parameter declares `type`, optional `default` and optional `description`. A parameter without a default is required at start. |
| Agent state | `agent.prompt` names a nonempty Markdown file inside the machine directory. `agent.name` optionally labels the child. An existing `prompts/_context.md` is prepended to each prompt. |
| Graph | Each state runs once. Mark each source `entry = true`. Use `next = "id"` for a chain or `next = ["a", "b"]` for fan-out. A node with several predecessors declares all of them in `join`, and each predecessor names that node in its `next`. |
| Data dependencies | `inputs = { local = "state.port" }` reads a required output from a direct or transitive predecessor. The validator checks reachability, source ports, joins and cycles. |
| Prompt binding | `{{name}}` reads a parameter or state input in one substitution pass. Unplaced inputs are appended to the prompt. A child can also read the typed values with `await rlm.factory.inputs()`. |
| Outputs | Required ports accept `text`, `int`, `float`, `bool` and `json`. The same types apply to params. `await rlm.factory.emit(port=value)` checks each value. Calls can set individual ports and replace earlier values. The parent asks the same child once for missing outputs. |

The loader reports the offending field for features outside this subset, including `kind = "python"`, `route`, loops, optional ports, `foreach`, `resident`, `retries`, per-state budgets, failure-policy overrides, roles, rubrics, file ports, enums and custom records.

## Budgets and results

| Run field | Default | Meaning |
| --- | --- | --- |
| `max_parallel` | 8 | Maximum active children admitted by this machine. The daemon also applies its own execution-slot limit. Accepts 1–64. |
| `max_children` | 10,000 | Total new child tasks admitted. A reminder using the same child ID consumes no new admission. Accepts 1–1,000,000. |
| `max_transitions` | 10 per state, capped at 10,000 | Maximum non-entry admissions. A join counts once. Accepts 1–10,000. |
| `budget` | Unset | Monotonic elapsed time for the run. Use a positive duration such as `90s` or `1h30m`. |

`await run(...)` returns a foreground report with `status`, `reason`, admission counts and per-state rows. A completed run has status `done`. A child failure or incomplete output after the reminder stops admission and returns `failed`. A run limit returns `budget_exceeded` with the specific `run.*` field. Once admitted, a child keeps its task ID and can finish independently. Rows marked `active` carry its last observed handle; refresh with `await rlm.collect([id])`. Rows marked `done` include the final answer and validated `outputs`.

The parent cell owns the run. A new call starts a new run. Background supervision and resuming an old graph after interrupt or daemon restart are outside the local subset.
