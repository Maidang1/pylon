# Session controls in the Python kernel

The preloaded `rlm` object can start an independent conversation from a persistent root. Use [ordinary children](agent-delegation.md) for bounded work whose results should return to the parent. The independent conversation has its own history.

```python
models = await rlm.find_models("review", limit=5)
if models:
    print(models[0].selector)
review = await rlm.create_session("Inspect the staged changes", name="Review desk")
print(review.session_id, review.session_file, review.model)
```

`find_models` searches the active provider. It returns up to 20 results, with exact matches ahead of prefixes and substrings. `create_session` also accepts `model`, `thinking` and `cwd`. The host checks the directory. The new root inherits the launch settings and permission mode. The initial message is text, including a leading exclamation mark. A returned handle identifies a started session. Check [the roster and message receipts](agent-messaging.md) for its progress.

From a child, `await rlm.progress_note("Checking parser fixtures")` updates the roster without prompting the parent. Use a short status of up to 512 UTF-16 code units. If an update arrives within ten seconds the result reports `accepted=False` and a retry delay. The existing note survives a restart. `await rlm.rename("reader")` renames the current agent. Supply a direct child's `session_id` to rename that child.

Use `await rlm.end_turn()` when a successful tool operation is itself the requested result. The current tool batch still completes. A failed cell does not suppress the model's repair step.

## Calling Pylon from an imported skill

A Python module loaded in a PTC worker can import the same session that the cell uses. No extra process, authorization grant or board is created. The `rlm` module is installed in the worker process only. A standalone Python interpreter has no host connection.

```python
from rlm import emit, host_request, host_request_sync, rlm
from rlm.board import board

async def review():
    handle = await host_request("rlm.run", {
        "prompt": "Check parser fixtures", "kwargs": {"name": "parser"}
    })
    batch = await host_request("rlm.collect", {"targets": [handle], "timeout_ms": 30000})
    emit({"application/json": batch["results"]})

def unread():
    return host_request_sync("rlm.inbox.count")["count"]
```

The bridge passes requests through the current worker's host call and permission checks. Use the async function in a coroutine. The sync form blocks the caller. The [integration test](../tests/rlm_host_bridge.test.ts) loads a separate Python file, spawns and collects a child, then uses the module in another cell.

- `rlm.run` maps a prompt and optional `name`, `model`, `thinking` and `subagentEffort` to a background child. These options can be nested in `kwargs`. Unsupported options such as a different working directory or a Factory definition raise an error. Use `rlm.create_session` or the [Factory API](factory-runtime.md) for those workflows.
- `rlm.collect` accepts a list of `targets` and returns `results` with child IDs, status and answer text. Omitting targets or passing an empty list includes retained children. `rlm.inbox.read` accepts `class`, `sinceMs` and `beforeMs`. Receipts use `arrivedAtMs` and `oldestArrivedAtMs` where applicable.
- `emit` displays one representation per MIME bundle. A supported base64 image takes priority over Markdown, plain text and JSON. Images share the 5 MiB cell allowance with other display calls. Vendor-specific JSON stays in ordinary bounded cell output with its MIME label.

## Long-running work

- `await goal.get()` reads the root's persistent goal. Use `await goal.create(objective, token_budget=20000)` for a requested new objective. `await goal.complete()` preserves any user-defined completion check. [Autonomous checks](autonomous.md) have separate per-prompt budgets.
- `await compact.status()` reads the current context budget. `await compact.run("Keep the failing fixture and next step")` schedules compaction at a safe boundary after the current tool batch. The live Python kernel survives.
- `rlm_heartbeat` manages the model's own [recurring reminders](heartbeat.md). User-created jobs are separate. The TUI can manage both.

```python
created = await rlm_heartbeat.create("Check the CI report", interval="5m", label="ci")
job_id = created["heartbeat"]["id"]
await rlm_heartbeat.update(job_id, status="pause")
await rlm_heartbeat.update(job_id, status="resume", delivery_mode="follow_up")
print(await rlm_heartbeat.list())
await rlm_heartbeat.delete(job_id)
```

Read matching inbox messages with `await rlm.inbox.read(inbox_class="heartbeat")`. `rlm.inbox_read` and `rlm.inbox_count` are also available. The [integration tests](../tests/rlm_controls.test.ts) exercise model requests, restart, rejected operations and prompt boundaries.
