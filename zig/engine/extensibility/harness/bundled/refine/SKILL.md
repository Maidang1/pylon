---
name: refine
description: Review repeated patterns in a session and propose a scoped prompt, memory, skill or subagent change.
---
Use `harness.search_history(query)` to locate actual examples. Separate one-off details from stable lessons. Choose a memory for a fact, a prompt note for guidance, a skill for a reusable operation or a subagent definition for a recurring role.

Use `/refine` for lessons specific to this session. Other sessions in the same project have their own local entries. Use `/refine global` only for an explicitly requested personal change. Inspect each target, scope and diff before accepting. A pending proposal has no effect until approved. Check `/refine history` for saved revisions and use `/refine rollback ID` to review the inverse change. A newer edit to the same entry can prevent a rollback.

Inspect both scopes before suggesting a duplicate. The Python kernel exposes the same local view through `harness`, `rlm.harness` and `rlm.get_harness_state()`.

Automatic refinement is off by default. Only the user should enable it with `/refine auto on` after considering the extra model charges. Use `/refine auto status` to check it and `/refine auto off` to stop it. A successful compaction can trigger one local review when foreground work settles. With `full_access` local edits save automatically. Other writable modes require approval. Prefer empty edits when the evidence is weak. Never promote a local lesson to global scope automatically.

```python
local = get_harness_state()
shared = rlm.get_harness_state(global_=True)
for view in (local, shared):
    for entry in view.search("offline fixtures", limit=3):
        print(view.scope, entry.kind, entry.id, entry.version, entry.content)
```

For a request to **review** changes, return the evidence and proposed edit for approval. Do not use the SDK to apply pending proposals. For an explicit request to **save** a verified fact, SDK writes use the active write policy. Check the existing entry before deciding to create or update it.

```python
old = harness.get("memory", "fixture-mode")
if old is None:
    saved = harness.create_memory("Offline tests", "Use the local fixture registry.", id="fixture-mode")
    assert local.entries["memory"][saved.id].version == saved.version
```

Record a skill only after checking its Python module and callable. Use a subagent entry for a reusable role and run it with `await rlm.spawn("Check fixtures", agent="local:fixture-reader")` once that role exists. After an actual verification, `harness.record_refinement("test run", ["Used fixture registry"], outcome="passed")` can capture the evidence. This event does not change an entry.
