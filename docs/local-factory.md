# Local Factory machines

A Pylon session can run an agent workflow from a directory containing Prime's format-1 `machine.toml`. The parent Python cell schedules ordinary RLM children under the session's current policy. The daemon holds port values. File outputs point to copies in child session storage.

## Find a machine by name

Put a machine and its prompt files in a directory named after the manifest's `name`. For a machine called `review`, Pylon searches these locations in order.

1. `<workspace>/.pylon/machines/review/machine.toml` for the current project.
2. The bundled machines directory, or `PYLON_MACHINES_DIR` when set.
3. `$PYLON_HOME/machines/review/machine.toml` for the current user. The default user directory is `~/.pylon/machines`.

```sh
pylon-agent factory list
pylon-agent factory list --json
pylon-agent factory validate review
pylon-agent factory run review --params '{"topic":"session undo"}'
```

`list` checks the immediate subdirectories offline. It reads manifests and Markdown prompts without importing project code or starting a daemon. The first directory with a `machine.toml` owns its name. If the project copy is broken or declares a different name, the listing reports a warning and running that name reports the error. Fix the project copy or pass the user copy's explicit path to run it.

`factory list --json` and `rlm.factory.list()` report machine names, sources, paths, required parameters and discovery warnings. Use a directory path, a manifest path or a Python `Path` to select a specific copy. See the [library guide](factory-library.md) for bundled machines, legacy `MACHINE.md` files, imports, exports and compilation.

## Run from the TUI

Open `/factory` to browse project, bundled and personal machines. Press `r` to refresh or Enter to validate the selection. The preview lists required parameters, dependencies, joins, `foreach` caps and run budgets. Validation makes no model request.

Runs are off by default in the TUI. Press `e` in the picker or type `/factory on` to enable starts from the terminal and the model. Use `/factory status` or `/factory off` to inspect or change this preference. An explicit CLI start remains available.

Press `x` for a machine with no required parameters. For a machine with parameters, use a JSON object directly in the composer.

```text
/factory validate review
/factory run review --params {"topic":"session undo"}
```

A foreground run opens a fresh root. Use `/rlm` for active children and `/context` for usage. The report includes outcomes, outputs and skipped items. Use `b` to start a [background run](factory-runs.md) with a checkpoint. Press `l` to inspect runs, stop a driver or resume a paused run.

## Run from the terminal

```sh
pylon-agent factory validate ./review
pylon-agent factory validate ./review --params '{"topic":"session undo"}' --json
pylon-agent factory run ./review --params '{"topic":"session undo"}'
```

`validate` reads the manifest, prompts and declarations offline using the packaged Python validator. Pass `--params` to check actual bindings; omitting it lists required parameters. `run` creates a fresh local daemon session, invokes the same Factory SDK as the REPL, and prints its session ID on stderr. The path can point to the directory or directly to its `machine.toml`.

In a terminal, each pending approval shows the requested action and accepts a single `y` or `yes`. With stdin or stderr redirected, pending approvals are rejected. Machine paths and parameter strings are sent as data. Factory CLI workers start in Python isolated mode. Validation parses each declared Python file without importing it. Running the machine can execute those files under the session's execution policy.

Add `--json` to print the full plan or run report on stdout. A run report includes `session_id` and any child task IDs. The command exits with 0 for a completed run, 1 for validation errors, failures or budget stops, and 130 on Ctrl-C. You can reopen the root with `pylon-agent resume SESSION_ID`.

## Run from the Python REPL

Given `review/machine.toml` and the two prompt files below, enter this in the parent REPL.

```python
plan = rlm.factory.validate("./review")
print(plan["dependencies"], plan["limits"])
run = await rlm.factory.run("./review", params={"topic": "session undo"})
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

## Review one file per child

To split the review by file, keep the header, parameters and `locate` state above. Replace `[run]` and `[states.review]` with the following tables and add `[states.summary]`.

```toml
[run]
budget = "5m"
max_parallel = 2
max_children = 10
max_transitions = 2

[states.review]
agent = { prompt = "prompts/review.md" }
inputs = { path = "locate.paths" }
foreach = { over = "path", max = 8 }
outputs = { finding = "json" }
next = "summary"

[states.summary]
agent = { prompt = "prompts/summary.md" }
inputs = { findings = "review.finding" }
```

Change `prompts/review.md` to ask for one result per file.

```markdown
Review {{path}} for {{topic}}. Read the path with
path = (await rlm.factory.inputs())["path"] and call
await rlm.factory.emit(finding={"path": path, "issues": issues})
with a list of issues, using an empty list for a clean file.
```

In `prompts/summary.md`, write `Summarize {{findings}} in file order.` The summary runs once after every selected review succeeds.

The `over` field names a local input bound to a predecessor's `json` or `list[T]` output. Its value must be an array at runtime. Each child receives one element under that same name, along with the other inputs and parameters. The required integer `max` accepts 1–256. Only the first `max` items run.

Each child emits values of the declared types. Factory gathers them in **input order**, even when children finish out of order.

| Selected items | Non-text output | Text output |
| --- | --- | --- |
| 0 | `[]` | Absent. A successor requiring this text fails to bind. |
| 1 | A one-element array | The emitted string |
| 2 or more | One value per item, preserving nested arrays | Emitted strings separated by a blank line |

The text report from `factory validate PATH` shows the input and its limit. `factory run PATH` shows how many items were selected, how many the limit skipped, and the index, task ID and status of each started child.

Use `factory validate PATH --json` to inspect the `foreach` declarations. In `factory run PATH --json`, `states.review.foreach.total` counts the original items and `truncated` counts those omitted by `max`. The ordered `instances` list contains each selected item's zero-based `index` and `status`, plus `id` and `session_id` once started. Completed instances include `result` and `outputs`. The state joins final answers with blank lines and publishes the gathered ports only after every instance succeeds.

## Route a Python result back through a loop

Save this as `iterate/machine.toml`. The first entry of `choose` receives `None` for the optional feedback input. Later entries read the last successful count. The route uses a required field of the emitted record.

```toml
format = 1
name = "iterate"
version = 1
description = "Visit a state twice, then report the count"

[types.decision]
again = "bool"
note = "text?"

[states.choose]
entry = true
kind = "python"
run = "step.py:choose"
max_entries = 3
budget = "10s"
retries = 1
inputs = { before = "choose.count?" }
outputs = { count = "int", decision = "decision" }
route = { on = "decision.again", true = "choose", false = "report" }

[states.report]
agent = { prompt = "report.md" }
inputs = { count = "choose.count" }
```

Save the function in `iterate/step.py` and write `Report the final count {{count}}.` in `iterate/report.md`. Run `pylon-agent factory run ./iterate --json`. The report shows two entries in `choose`, one agent child and two transitions.

```python
async def choose(inputs):
    n = (inputs["before"] or 0) + 1
    return {"count": n, "decision": {"again": n < 2}}
```

A Python node takes a dictionary of parameters and bound inputs and returns a dictionary of declared outputs. Both synchronous and async top-level functions work. Each attempt runs in a fresh isolated interpreter with the kernel's working directory and sandbox. It uses the existing `sh.start` permission check without escalation. Only run machines whose code you trust. The node can import sibling modules. Inputs and results cross the process boundary as JSON. Prints go to stderr and a failed process reports the tail of its diagnostics.

## Supported format

| Declaration | Local behavior |
| --- | --- |
| Header | `format = 1`, lowercase `name`, positive integer `version` and nonempty `description` are required. `author` is optional. |
| `[params]` | Each parameter declares `type`, optional `default` and optional `description`. A parameter without a default is required at start. |
| Agent state | `agent.prompt` names a nonempty Markdown file inside the machine directory. `agent.name` optionally labels the child. An existing `prompts/_context.md` is prepended to each prompt. Choose `agent.model` or a shared `agent.role` from `[roles]`. An explicit `agent.thinking` overrides the role default. |
| Rubric | `agent.rubric` names a TOML file of ordered `[[rule]]` entries. Each has a unique `id`, a `check` that accepts prompt placeholders, and a `default` severity. See [directory roles and rubrics](factory-library.md#directory-roles-and-rubrics). |
| Python state | Use `kind = "python"` and `run = "nodes/file.py:function"` inside the machine directory. Only agent states accept `foreach`. |
| Graph | Mark sources `entry = true`. Use `next = "id"` or `next = ["a", "b"]`. For a parallel fan-in use `join = ["a", "b"]` and have both members name the join in `next`. Each new combination of settled member entries fires at most once. |
| Route | In place of `next`, switch on a required `bool` or `enum(a,b)` output or a required field of a record. Supply a target for every value. A route cannot enter a join directly or switch on aggregated foreach outputs. |
| Loops | `max_entries` defaults to 1 and accepts 1–1,000,000. A transition to an exhausted state increments `blocked` without entering it. Set a limit for each state that should repeat. |
| Data dependencies | `inputs = { local = "state.port" }` reads a required output from a direct or transitive predecessor. Append `?` for an optional binding. An absent value gives `None`, or zero items for a foreach source. Entry and self inputs must be optional. |
| Prompt binding | `{{name}}` reads a parameter or state input in one substitution pass. Unplaced inputs are appended to the prompt. A child can also read the typed values with `await rlm.factory.inputs()`. |
| Outputs | Required ports accept `text`, `int`, `float`, `bool`, `json`, `enum(a,b)`, named records from `[types.name]` and `list[T]`. Agent states also accept top-level `file` ports. A record field may be omitted when its type ends with `?`. Output ports and list items are required. The parent asks each child once for missing outputs. |

## Output checks and repair

Directory machines and v1 states with an `emit` contract check each submitted port. A single invalid port rejects the entire call before any file is copied or value is published. The error lists each offending port with its field path. Previously accepted port values survive the rejection.

For a `json` port, `await rlm.factory.emit(data=None)` fails. Use a value such as `{"detail": None}` when the null belongs inside a JSON document. Zero, false, empty strings and empty arrays count as values of the corresponding types. The same top-level check applies to a Python state's returned dictionary when it has an emit contract. A v1 state without that contract can still capture a named JSON null from its answer.

If a child finishes with ports outstanding, the parent sends one request to that child naming the missing ports. A successful repair keeps earlier values and records a `repaired` event in managed runs. If the child finishes again with missing values, the entry fails with `missing_output` and follows its failure policy. Even with `retries` set, this failure never automatically starts a replacement writer. Invalid Python results still use the state's retry allowance.

## Independent joins in v1 machines

A `MACHINE.md` or inline machine can send several joins to one state. For example, use these transitions with entry states `a`, `b` and `c` and set `max_entries` to 2 on `report`.

```json
[
  {"from": ["a", "b"], "to": "report"},
  {"from": ["b", "c"], "to": "report"}
]
```

Each transition waits for its own sources. If only `a` and `b` settle, the first join can run. If all three settle, both joins can run. Each join fires once per combination of settled source entries. Even identical transitions count separately. Plain edges and joins share the target's entry limit. A managed run preserves queued joins and previously seen combinations when it pauses at a transition limit.

`factory validate PATH --json` lists targets with one join in `joins` and targets with several in `join_groups`. The latter preserves declaration order and duplicates. The directory format has one `join` per target, so `factory convert` rejects multi-join targets.

## File outputs

Declare `outputs = { report = "file", count = "int" }` on an agent state named `write`. Bind it downstream with `inputs = { source = "write.report" }`. The child can publish a binary or text file using a string or a Python path.

```python
from pathlib import Path

receipt = await rlm.factory.emit(report=Path("out/report.pdf"))
assert receipt["missing"] == ["count"]
await rlm.factory.emit(count=3)
```

The source must be a regular file in the workspace. Relative paths use the child's current directory at the call. Pylon resolves symlinks, rejects paths escaping the workspace and checks read access through the host. A `file` parameter only supplies a path string. Python states can consume copies but cannot emit files. A list or record output cannot contain file ports.

Each call checks all supplied values and sources, then creates fresh files under the host-assigned `$RLM_SESSION_DIR/factory-files/<port>/<emit-id>/`. The SDK publishes the absolute paths together through the daemon. A rejected call leaves earlier accepted outputs intact. Publishing the same port again changes its value and retains the previous copy. Existing files are never overwritten, and a caller cannot choose the destination. Downstream code reads the copy with `Path((await rlm.factory.inputs())["source"]).read_bytes()`.

## Resident agents

Use `resident = true` on a terminal agent, or `"lifecycle": "resident"` in a v1 spec. Omit outputs, retries, foreach, next and route. A resident can receive inputs and holds one `max_parallel` slot. Leave capacity for other work. A graph that queues work behind a full set of residents reports a stall.

A foreground run returns the child's handle once admitted. Its `resident` status does not imply that the first answer is ready. In the owning session, use `await rlm.send(id, message)`, `await rlm.collect([id])` or `await rlm.delete_subagent(id)`.

The daemon retires a managed driver's children when it exits. A background run therefore stays `running` while it owns residents. Inspect it with `pylon-agent factory status RUN_ID --json` and use `pylon-agent factory stop RUN_ID` to release them. Resuming starts fresh resident children from saved bindings. A run budget can also pause the driver.

## Budgets and results

| Run field | Default | Meaning |
| --- | --- | --- |
| `max_parallel` | 8 | Maximum simultaneous agent children and Python calls. The daemon also applies its own execution-slot limit. Accepts 1–64. |
| `max_children` | 10,000 | Total new child tasks admitted across the run. Each agent attempt counts once. Python states, empty arrays and reminders using the same child ID cost nothing. Accepts 1–1,000,000. |
| `max_transitions` | 10 per state, capped at 10,000 | Number of transitions into states, including re-entry. Initial entry states cost nothing. A join or a `foreach` state counts once, including an empty expansion. Accepts 1–10,000. |
| `budget` | Unset | Monotonic elapsed time for the run. Use a positive duration such as `90s` or `1h30m`. |

A state can declare its own `budget` up to the run budget. Each Python attempt uses that timeout, falling back to the run budget or 60 seconds. `retries` allows 0–10 additional attempts per instance after a child failure, Python exception or invalid Python result. Permission denials, binding errors and timeouts do not automatically retry. An agent gets one reminder for missing outputs on its existing handle.

Set `failure_policy` in `[run]` or override it on a state. The default `escalate` pauses a managed graph and returns `failed` in the foreground. `fail_fast` stops admission immediately. `continue` records the failure, follows unconditional edges and returns a failed result after the remaining work settles. No route fires without its output.

`await rlm.factory.run(...)` starts a new foreground graph. Inspect `status`, `reason`, `children`, `transitions` and `states`. A completed graph returns `done`. Unselected branches show `skipped`. Each state shows the latest entry and retains earlier entries in `history`. Retried instances retain prior handles in `attempts`. Rows marked `done` include `result` and validated `outputs`. After a foreground stop, an agent with an active handle or `may_still_be_running` can finish independently. Check it with `await rlm.collect([id])`.

A run limit returns `budget_exceeded` with the specific `run.*` field. Explicitly resuming a managed graph acknowledges that limit for the rest of the run. Other limits and per-state entry caps still apply. Managed checkpoints preserve completed nodes, individual foreach results, join generations, queued arrivals, elapsed running time and counters. Interrupted attempts run again, so make external side effects safe to repeat. Changing the manifest, prompts or a declared Python target can invalidate the checkpoint. Imported helper files are outside that fingerprint.
