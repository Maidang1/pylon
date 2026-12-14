# Factory activity over Prime daemon RPC

Use `pylon-agent rpc --prime --daemon --session SESSION_ID` with the same local
`PYLON_HOME` as pylond. Enable Factory with `/factory on` in the TUI. Send one
JSON object per line. The reply echoes the request ID and carries either
`success: true` with `data` or `success: false` with `error`.

```jsonl
{"id":"1","type":"factory_activity","action":"library"}
{"id":"2","type":"factory_activity","action":"library","specId":"review"}
{"id":"3","type":"factory_activity","action":"graph"}
{"id":"4","type":"factory_activity","action":"status","runId":"0123456789abcdef0123456789abcdef"}
{"id":"5","type":"factory_activity","action":"node","runId":"0123456789abcdef0123456789abcdef","specId":"review","entry":0,"instance":0}
{"id":"6","type":"factory_activity","action":"watch","runId":"0123456789abcdef0123456789abcdef","timeoutMs":2000}
{"id":"7","type":"factory_activity","action":"overview"}
{"id":"8","type":"factory_activity","action":"run","specId":"local-review"}
{"id":"9","type":"factory_activity","action":"stop","runId":"0123456789abcdef0123456789abcdef"}
{"id":"10","type":"factory_activity","action":"resume","runId":"0123456789abcdef0123456789abcdef"}
```

Use a name from `machines` for request 2, a run ID from `runs` for requests
4–6 and a state ID from that run's `machine.order` for request 5.
Request 8 starts real work. Substitute a registered local spec ID and use the
returned `runId` for requests 9 and 10. Wait for `stopped` before resuming.

| Action | Selector | Result |
| --- | --- | --- |
| `library` | none | The offline [machine library](factory-library.md) with `ok`, `machines` and `warnings` |
| `library` | `specId` | A library machine by exact name, including its static graph, parameters, files and state-to-file mapping. Paths are rejected. |
| `list`, `runs` | none | All owned background runs, newest first, as compact snapshots in `runs` |
| `graph` | none | Owned running, stopping and paused runs plus the latest 20 terminal runs, oldest first. `factorySpecs` counts local registered definitions only. |
| `graph` | `specId` | Static graph of a [session registration](factory-runtime.md), with `runId: null` |
| `graph` | `runId` | One compact snapshot with nodes, transitions, events, usage and budget as available |
| `peek` | none | Compact list without the spec count. Leaves interrupted records untouched and marks a missing driver with `armed: false`. |
| `status` | `runId` | Full public snapshot including the saved report and output values |
| `inspect` | `runId` | Status plus the driver's saved `files` and `stateFiles` when available |
| `node` | `runId`, `specId`, optional pair `entry` and `instance` | One state's history and the selected entry and instance details |
| `watch` | `runId`, optional `timeoutMs` | One compact graph with `changed` indicating whether the run changed during the wait |
| `overview` | none | Active and paused runs across owners in this workspace, plus `warnings` |
| `run` | `specId` | Starts a registered machine and returns `runId`, `specId`, `name`, `nodes` (count), `maxParallel`, `started` and `pending` |
| `stop` | `runId` | Interrupts the driver and its children. Returns `runId`, `state` and `cancelled` |
| `resume` | `runId` | Continues a paused or stopped run. Returns `runId`, `state`, `started` and `pending` |

## Control a run

The three writes require Factory enabled and a running kernel in the attached
root session. The daemon checks the attachment and owner before acting. Only
the user-facing Factory controls can change the opt-in. `start`, `enable`,
`disable`, `delete` and `interrupt` are invalid activity actions.

Register a definition with `rlm.harness.create_factory` in that session.
`run` looks up only that registration. Library names alone, paths, inline
specs and parameter overrides cannot launch through this endpoint. Pylon
checks the registration with its isolated SDK. The daemon matches the digest
of the checked arguments against the owner's registry, preflights explicit
models against the configured provider, credentials and user `allowedModels`
patterns, and snapshots the definition for the
driver. Named harness subagent references require live SDK resolution and
are refused here. Inline subagents in registered definitions work. Drivers
inherit the owner's permission mode and launch options. The normal scheduler,
execution approvals and cancellation path still apply.

Pylon uses a separate driver session per attempt. The RPC loop samples the
saved run until it sees an admission in this attempt, a state change out of
`running`, or five seconds pass. `started` lists distinct state IDs with
observed spawn or Python-start events. `pending` lists states still pending
at that sample. The first sample can precede further parallel admissions.
Use `watch` or `status` to follow progress and check the final result.

`stop` waits up to five seconds for driver retirement. A `stopping` reply
has an empty `cancelled` list. A completed stop lists interrupted and pending
states. Repeating it returns an empty list. Stopping a finished or failed
run records `stopped` and permanently prevents resuming that run. Otherwise
`resume` checks that the previous driver and child tree have retired and
reuses the saved checkpoint, accepted outputs and original registration.

## Read the overview

Prime routes `overview` through its supervisor. Pylon reads daemon records
for known root sessions in the attached workspace, including other owners.
The daemon rechecks opt-in before scanning. This read never reconciles,
resumes or acknowledges another run. Each row identifies `ownerId`,
`ownerName`, `runId`, `specId`, `name`, `state` and `saved`. The list keeps
running, stopping and paused runs. Drivers retire their children on exit.
Rows without a live driver carry `saved: true` and omit elapsed time.
For unloaded owners, saved records older than 24 hours are omitted.

Only machine state IDs, node and instance statuses, live handles and available
usage counters cross the ownership boundary. The daemon omits raw errors,
prompts, answers, file paths, events, transition guards and reports. Use the
owner's session for detailed reads or controls. Seeing a run here grants
no control over it.

## Select a node

For `node`, the request's `specId` names a **state**. The response's `specId`
identifies the machine. Read `state.instances` for the valid pairs. Each row
has an `entry` and an `index`. Send these as `entry` and `instance`. Both are
zero-based integers. Instance numbers continue across entries of the same
state. A retry increments `attempt` on the same instance.

Omit both selectors for the latest entry's last instance. A state that
never ran returns `entry: null` and `instance: null`. An empty expansion has
an entry and no instance. A partial pair, explicit nulls or a pair absent
from that entry fails the request.

`entry.outputs` contains a JSON text preview of the whole entry's outputs,
including aggregate outputs for a foreach state. `instance.inputs` contains
JSON text with the selected inputs and parameters. Each has a 16 KiB limit.
`instance.prompt` and `instance.answer` each have a 64 KiB UTF-8 limit.
Check `outputsTruncated`, `inputsTruncated`, `promptTruncated` and
`answerTruncated` before using a preview. The stored values remain intact.
The daemon records the rendered prompt when the driver admits the child.
Older runs and unadmitted children can lack these fields and return null.
Python calls have an empty prompt. Template edits do not change a saved prompt.

## Wait for a change

`timeoutMs` accepts integers from 0 through 60000. Omitting it or using zero
returns immediately with `changed: false`. A positive wait compares the
initial run state, pause reason, transition count, state entries and instance
statuses with the latest saved graph. A change returns `changed: true`.
Ledger updates alone leave the wait pending. An unchanged run, including a
terminal run, returns `changed: false` at the deadline.

The RPC loop checks the saved graph about every 100 ms and at expiry.
Changes that revert between samples can be missed. Each request receives
one reply with its original ID. Other commands can complete first, so match
replies by ID. End of input drains pending watches. A watch never stops,
resumes or acknowledges a run.

## Scope and limits

The daemon adapter selects the session before calling
`try @import("factory_activity.zig").handle(b, p)`. The handler returns false for
unrelated commands. Capability advertisement and selection belong to the caller.

The adapter adds the attached session ID to native controls. The daemon checks
the attachment, workspace and record owner before returning a run. A daemon
that cannot confirm this scope must be restarted. The graph's `sessionId` identifies
the current driver. Ownerless CLI runs and other sessions' runs stay out of
the scoped graph. Use [workspace controls](factory-runs.md) for those runs.
The local registry comes from `session.paths` and `factory-specs.json`.
An empty graph or peek is available before opt-in when the session has no runs.

The isolated Python SDK builds the snapshots without starting a kernel,
spawning a model or running project nodes. Templates requiring live harness
subagent resolution can fail offline. Graph reads never resume work or
acknowledge events. Native reads can reconcile a vanished driver to its
persisted terminal state. Status leaves ledger delivery to the kernel.

Pylon adds `list`, `runs` and `inspect` to Prime's read actions. The reference
for worker actions is `pa-daemon/src/factory_activity.rs`, the engine's
`session_engine/factory_host.rs` and `prime-agent-runtime/src/rlm/factory.py`.
The supervisor's `clients.rs` and `factory_overview.rs` define the separate
overview route and its display fields.
