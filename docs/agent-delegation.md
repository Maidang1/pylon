# Delegating work with Pylon

Use `rlm.spawn` for a child you want to track, or `rlm.gather` for a batch.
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
in task dictionaries passed to `gather`. Existing string tasks and the `name`,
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
Use `await rlm.collect()` to inspect queued and running children, or
`await rlm.collect([worker["id"]], timeout_ms=5000)` for a bounded wait.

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
