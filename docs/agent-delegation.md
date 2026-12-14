# Delegating work with Pylon

Use `rlm.spawn` for one child, `rlm.spawn_many` to track a batch in the
background, or `rlm.gather` to wait for a whole batch.
Give each writer the smallest useful scope. Supply a check that can fail if the
work is incomplete.

```python
worker = await rlm.spawn(
    "Fix empty names in the widget formatter",
    name="formatter",
    contract="format_name(value) returns a string. Preserve the public signature.",
    constraints=["Use the standard library", "Leave the tests unchanged"],
    owned_paths=["widgets/formatter.py"],
    success_criteria=["Empty input returns an empty string", "Existing examples pass"],
    verify="python3.12 -m unittest tests.test_formatter",
)
result = await rlm.wait(worker["id"])
if not result["ok"]:
    print(result["result"], result["verification"])
```

All five delegation fields are optional keyword arguments. The same fields work
in task dictionaries passed to `gather` and `spawn_many`. Existing string tasks and the `name`,
`agent`, and `model` options still work.

| Field | Value | Behavior |
| --- | --- | --- |
| `contract` | String | Describes the interface or handoff other workers depend on. |
| `constraints` | List of strings | Gives the child relevant rules and context. |
| `success_criteria` | List of strings | Tells the child what to deliver and report. |
| `owned_paths` | List of strings | Restricts SDK writes and coordinates sibling scheduling. An empty list denies all SDK writes. |
| `verify` | Shell command string | Requests an independent host check of completed work. |

Use nonblank strings. The child receives the contract, constraints, criteria,
and effective paths in its instructions on every turn. The host keeps the check
separate from those instructions. Prose requirements alone do not run checks.

## Concurrent writers

```python
results = await rlm.gather([
    {"task": "Update widget internals", "owned_paths": ["widgets"]},
    {"task": "Adjust exports", "owned_paths": ["widgets/__init__.py"]},
    {"task": "Update examples", "owned_paths": ["examples"]},
    {"task": "Review the specification", "owned_paths": []},
])
```

The exports worker waits for the first worker to finish, including verification.
The examples worker and reviewer can run concurrently. Results stay in input
order. A worker trying to wait on a sibling queued behind its own scope gets
`CannotWaitOnConflictingSibling`. Let the parent coordinate those tasks.

Paths are literal workspace-relative files or directories. A directory includes
its descendants. Use `.` for the workspace. Absolute paths, `..` components,
protected Git paths, and paths resolving outside the workspace are rejected.
The scheduler compares path components and resolved symlink targets. The host
checks both the requested path and its resolved target before `fs.write`,
`edit.create`, or `edit.replace`. The usual permission checks still apply.

A nested worker inherits its parent's scope when omitted and may narrow it.
An unscoped parent can still start unscoped workers with the original behavior.
Coordination covers scoped siblings of the same parent. It does not lock out
the parent, unrelated sessions, or unscoped workers. Direct Python I/O, shell
commands, and external tools use the session's normal permissions and sandbox.
They do not enforce `owned_paths`. Choose checks that avoid changing shared files.

## Processing results as children finish

```python
pending = await rlm.spawn_many([
    {"name": "api", "task": "Review the API", "owned_paths": []},
    {"name": "tests", "prompt": "Find missing tests", "owned_paths": []},
], max_concurrency=2)
while pending:
    rows = await rlm.collect(pending, timeout_ms=5000, wait_any=True)
    for row in rows:
        if row["settled"]:
            print(row["name"], row["status"], row["ok"], row["result"])
    pending = [row["id"] for row in rows if not row["settled"]]
```

`spawn_many` returns background handles in input order once all spawn requests
succeed. Each entry needs a unique, nonblank `name` and exactly one of `task`
or `prompt`. You can also specify `agent`, `model` and the delegation fields
above. The SDK checks the whole nonempty batch for valid fields and types
before starting. The positive integer `max_concurrency` defaults to 8 and
limits simultaneous spawn requests. The daemon still runs up to four children
at a time and serializes overlapping scopes. Use `max_concurrency=1` if
admission order matters.

If a spawn request fails, the SDK raises the error, stops submitting specs and
cancels outstanding requests. Children already admitted remain visible through
`await rlm.collect()`. A child that fails during execution reports its own
status in the results.

`collect()` snapshots all direct children. Pass a list of IDs, handles or both
to select children in order. Repeated IDs appear once and `collect([])`
returns immediately with an empty list. The default `timeout_ms=0` takes a
snapshot immediately. A positive timeout waits for all selected children
unless `wait_any=True`, which returns when any selected child has settled.
Every call returns the whole selection, even at the deadline. Already settled
children count immediately, so remove them before the next wait.

`settled` is true for `done`, `failed` and `killed`, and false for `queued` and
`running`. `duration_ms` matches `elapsed_ms` for the current run, including
queue time and verification. It stops at completion and restarts when a
finished child receives a follow-up. `input_tokens` and `output_tokens` are
the provider-reported totals for that child session across turns. They start
at zero and add up to `tokens`. Use [`/context`](usage-costs.md) to inspect the tree totals, cache use and estimated costs.

## Notifying a worker from the board

```python
receipt = await rlm.board.post("api", "@tests Check the new empty-name case")
for target in receipt.get("mentions", []):
    print(target["name"], target["status"], target["error"])
```

The root can mention its direct children. A worker can mention its own
children and siblings. Use `rlm.send("parent", ...)` to contact a parent.
A new mention can wake a saved child after a restart. Reopening an old post does not replay its wake. For another root in the same workspace use [direct messages](agent-messaging.md).

Put `@name` in the message body. Names match exactly and can contain ASCII
letters, digits, underscores and hyphens. You can also use a task ID or
session ID to distinguish workers with the same name. Email addresses and
`@@name` are ignored. Each committed revision can notify a worker once.
The notice points to the post's sequence so the worker can inspect it with
`await rlm.board.read(since_seq=seq - 1)`. Check the returned sequence
because a newer revision can replace a keyed post.

Plain posts still return `post` and `updated`. A post with mentions also
returns `mentions` in first-seen order. `woken` schedules a completed worker
in its existing session. `queued` adds a follow-up to a busy or queued
worker. Use `rlm.wait` or `rlm.collect` on your children to check completion.
Self-mentions and additional aliases report `self` and `duplicate`.
Unresolved, ambiguous or closed targets report `not_found`, `ambiguous` or
`closed`. A failed dispatch reports `failed` with the host error. The
post remains saved even if a notice cannot be delivered.

Only the first 16 distinct mentions are considered. `mentions_truncated`
flags any excess. Each author can request up to 32 automatic wakes in a
rolling minute. Further attempts report `rate_limited`.

## Reading messages from children

A direct child can send a message with `await rlm.send("parent", "Tests pass")`.
The root can inspect the unread count and read just one child's messages.

```python
summary = await rlm.inbox.count()
if summary["count"]:
    rows = await rlm.inbox.read(sender="tests", since_ms=summary["oldest_arrived_at_ms"])
    for row in rows:
        print(row["arrived_at_ms"], row["sender"], row["message"])
```

`count()` leaves messages unread. It returns `count`, `oldest_arrived_at_ms`
(`None` when empty) and `classes` (for example, `{"agent-message": 2}`).
`read()` returns messages in arrival order and removes only matches. Filters
combine by AND. `sender` matches the child's name exactly. Epoch milliseconds
start at `since_ms` inclusive and end at `before_ms` exclusive. Each row also
includes `id`, `sender_session_id` and `inbox_class`.

`await rlm.inbox()` still drains everything and returns only `sender_session_id`
and `message` per row. Only messages sent directly to the root enter its
inbox. Other agent messages remain conversation follow-ups. Each root keeps
its own unread messages in `inbox.json` under its session artifacts. They
survive daemon restarts. Ephemeral runs use temporary storage. A failed
write raises an error and leaves the previous unread set intact.

## Reading the evidence

`wait`, `collect`, `gather`, and `spawn(..., background=False)` return the child's
answer in `result`. A completed conversation has `status == "done"` even if the
check failed. For a verified task, `ok` and `accepted` require both completion
and a successful check. A failing check can therefore look like this.

```json
{
  "status": "done",
  "ok": false,
  "accepted": false,
  "result": "I fixed the formatter.",
  "verification": {
    "command": "python3.12 -m unittest tests.test_formatter",
    "passed": false,
    "exit_code": 1,
    "stdout": "",
    "stderr": "FAILED (failures=1)",
    "timed_out": false,
    "truncated": false
  }
}
```

The host runs the parent-supplied command through `sh.run` in the workspace,
with the usual hooks, approvals, sandbox, cancellation and default 120-second
timeout. Exit code zero without timeout passes. Each output stream is limited
to 4096 bytes. A blocked or unavailable check reports `verification.error`.
A hook changing the command or working directory cannot produce a pass for
the requested check. While work is pending, `verification.passed` is null.

Reading a result never reruns the check. A follow-up via `rlm.send` reuses
the scope and checks the updated work again. If a message arrives during a
check, the host discards that observation and checks after the new turn.
A failed check triggers no automatic repair or model review. Without `verify`,
`ok` retains its original completion meaning and the verification and acceptance
fields are absent.
