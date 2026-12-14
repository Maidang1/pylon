# Background Factory runs

Open `/factory` to browse local and bundled machines. Use Enter to validate the selection. Press `e` or run `/factory on` to enable starts from the terminal and the model. Press `x` to open a fresh foreground driver or `b` to start in the background. The daemon keeps this choice under `PYLON_HOME`. It refuses to disable the feature while a driver is active. An explicit CLI start is independent of this preference.

## Follow the work

Press `l` in the picker or type `/factory runs` to open the workspace run list. Use ↑ and ↓ to select a run. The list refreshes automatically and keeps the selected run in focus when another run starts. Enter opens its driver session. Press `s` and confirm with `y` to stop a running driver, `u` to resume a stopped or paused run and `m` to return to machines.

### Inspect a run in the terminal

Open `/factory graph RUN_ID` directly or press `g` on a run. To diagnose a failed route, select the decision node, check which guard fired, then press Enter to compare its output with the condition. Use `e` to find the retry or error that followed.

| View | Keys | What you can inspect |
| --- | --- | --- |
| Runs | `g` graph, `n` node, `e` events, Enter driver | Run and session IDs, outcome, dependencies and short output previews |
| Graph | ↑/↓ or click a node row, Home/End first or last node, Enter inspect, `f` files | Active nodes, time budget, parallel slots, settled attempts, child and transition counts, incoming and outgoing edges |
| Node | ↑/↓ scroll, Home/End, ←/→ switch foreach instances, Enter or `f` files, `o` open the selected child session when available | Outputs, failure reason, answer, previous attempts and loop entries. The first foreach position shows the aggregate |
| Files | ↑/↓ or click a file row, Home/End first or last file, Enter or → open | Saved templates and the selected node's artifacts, with a scrollable preview |
| Open file | ↑/↓ scroll, Home/End, `v` Markdown source or preview, Esc or ← back to files | Read-only Markdown, inline diagrams and formatted JSON |
| Events | ↑/↓ or click an event, Home follow latest, End oldest, Enter inspect the current node when linked | Sequence, stage, guard, instance, attempt, answer preview and errors |

PgUp/PgDn and the mouse wheel scroll details. Press `r` to refresh, Esc to step back or `l` to return directly to the run list.

### Read the graph

The graph places parallel branches side by side. Follow arrows downward and look for `↺` on a returning branch. A double border and `▸` mark the selected node. Changing the selection brings its box into view. A box shows the node's status and, for an expanding group, the running and queued counts. Child rows show the instance index, zero-based entry number, status glyph and session ID. Open the node for the full ID. Only spawned sessions appear.

Below 64 columns, or when the graph is too dense for readable boxes, the inspector keeps the selectable rows and the selected node's details. In the rows, `+` joins dependencies and `|` separates alternative routes. The full guard text follows the budget and active nodes. A solid `▼` with a check mark indicates a recently fired route. The `✓ fired #N` marker in the details identifies the exact guard and event, even when several guards lead to the same node. It covers the ten most recent distinct transitions in the event window.

The graph and event pages use the run list's `factory.activity` snapshots. Times and counters reflect the last saved progress. A stopped run can retain a previously active checkpoint, which the panel labels interrupted. Events appear newest first, up to the latest 200 per run. Moving down pins that sequence while newer events arrive. Inspecting the graph or events leaves inbox delivery and event stages unchanged.

### Inspect templates and artifacts

To trace a decision, press `f` on its graph row. Open the template, then press Esc, select an output such as `outputs/valid.json` and press Enter. For a particular `foreach` item, open the node first and select the instance with ←/→. The file page shows the chosen instance and its status. Esc restores the previous selection and scroll position. From either file view, `f` returns directly to the node or graph.

- **Templates** come from the driver's first saved progress. Directory machines include the declared Python module or the prompt and shared context. A shared file is stored once. For inline and `MACHINE.md` machines, each virtual template contains a prompt or a description of the Python call. The inspector renders [Markdown and Mermaid diagrams](factory-markdown.md) in prompts and answers. A template snapshot holds up to 128 KiB of UTF-8 per file and 1 MiB per run. The page marks truncated content. Older runs may have no recorded templates.
- **Artifacts** come from the report as it refreshes. String outputs appear as `outputs/NAME.txt`, other values as `outputs/NAME.json`. The answer and failure message appear as `result.md` and `error.txt` when present. These labels exist only in the inspector. A path in a result remains literal text.

Opening Files requests `factory.control` with `action = "files"` and the run ID. The daemon reads the saved record for this workspace and replies with `factory.activity` containing `runs[0].files` and the node-to-path mapping in `runs[0].state_files`. Regular graph and run replies omit template text. The file request takes no file path, executes no project code and leaves the checkpoint, driver state and event ledger unchanged. Edits to the machine directory after the run do not change the saved view.

## CLI

For scripts, substitute a local machine name or directory and the ID returned by `start`.

```sh
pylon-agent factory start review --params '{"topic":"parser"}' --json
pylon-agent factory runs --json
pylon-agent factory status RUN_ID --json
pylon-agent factory graph RUN_ID --json
pylon-agent factory watch RUN_ID --json
pylon-agent factory stop RUN_ID
pylon-agent factory resume RUN_ID
```

A start receipt means the daemon admitted the run. Check the terminal state and the report to establish which nodes succeeded. Closing the client leaves the driver running. A stop interrupts its turn and descendants.

## From Python

```python
job = await rlm.factory.start("review", params={"topic": "parser"})
run_id = job["run_id"]
view = await rlm.factory.watch(run_id, timeout=5, compact=True)
print(view["state"])
```

`await rlm.factory.runs()` shows runs owned by this root. Use `await rlm.factory.graph(run_id)` to inspect dependencies. The driver posts a `factory-progress` message to the owning session on completion. Read it with `await rlm.inbox_read(inbox_class="factory-progress", sender=run_id)`. See [runtime specifications and events](factory-runtime.md) for inline machines, registration, interruption reasons and event history.

## Recovery

The daemon saves the machine, inputs and checkpoint in a private run record. The public view excludes the checkpoint. For directory machines the driver checks a digest of the machine and Python sources before reusing previous progress. Restore the original sources or start a new run if the digest has changed.

A resumed run gets a new driver attempt. Committed nodes and completed `foreach` items can be reused. Inspect partial writes and external effects before retrying a node interrupted before its checkpoint. The daemon marks interrupted drivers stopped after a restart and waits for explicit resume. A completed run cannot be resumed.

See the [machine library](factory-library.md), [local graph syntax](local-factory.md), [driver integration tests](../tests/factory_runs.test.ts) and [terminal inspection test](../tests/factory_tui.test.ts).
