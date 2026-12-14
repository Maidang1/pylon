# Factory runtime

Enable background drivers with `/factory on` in the terminal. A root session can register a JSON machine without creating a project file. The session owns its registry and the daemon owns its runs. Use `rlm.factory.help()` for the short reference.

## Register and launch

```python
dag = {"nodes": [
    {"id": "plan", "subagent": {"prompt": "List the files that need review."},
     "outputs": [{"name": "summary", "type": "text"}]},
    {"id": "review", "subagent": {"prompt": "Review these files: {summary}"},
     "inputs": [{"name": "summary", "type": "text", "from": "plan.summary"}]},
]}
entry = rlm.harness.create_factory("Review", "Plan and review changes", id="review", dag=dag)
template = await rlm.factory.graph(entry.id)
job = await rlm.factory.run(entry.id, name="First pass")
rid = job["run_id"]
```

Choose exactly one of `dag=` and `machine=`. The short form is `rlm.factory.register("review", dag=dag)`. A DAG derives its edges from input bindings and `depends_on`. Each node runs once. Native machine dictionaries use `states`, explicit `entry` flags and `transitions`. Guards support `eq`, `ne`, `lt`, `lte`, `gt`, `gte`, `contains` and `exists`. A list in `from` joins its sources. Bound parameters belong in the spec's `params` object. Pass `params=` at launch only for directory machines.

```python
machine = {
    "run": {"max_parallel": 3, "max_transitions": 8},
    "states": [
        {"id": "discover", "entry": True,
         "subagent": {"prompt": 'Return a JSON object with an "items" array of file paths.'},
         "outputs": [{"name": "items", "type": "json"}]},
        {"id": "review", "subagent": {"prompt": "Review {item}."},
         "inputs": [{"name": "item", "type": "json", "from": "discover.items"}],
         "foreach": {"over": "item", "max": 8}},
    ],
    "transitions": [{"from": "discover", "to": "review",
                     "when": {"output": "items", "op": "exists"}}],
}
job = await rlm.factory.run_machine(machine, name="Review a dynamic list")
```

`run_machine` also accepts a DAG dictionary. Inline definitions travel with the run and never enter the registry. For Python nodes use `"python": {"import": "steps", "callable": "choose"}` for a workspace file `steps.py`. The worker checks the path and callable, requests `sh.start` permission and runs the function with a JSON input dictionary. It expects a dictionary of declared outputs. Inline agents can capture text or a final JSON object. Typed directory agents use `await rlm.factory.emit(...)` as described in [Local Factory](local-factory.md).

`rlm.harness.get("factory", id)` and `rlm.harness.list("factory")` inspect the session's entries. `update_factory(id, title, content, ...)` preserves the previous spec if you omit both forms. `delete_factory(id)` removes a template. Both operations leave admitted runs intact. A registered ID takes precedence over a library name. Pass an explicit directory path to bypass that lookup. Existing `await rlm.factory.run(path)` calls wait for a final report. Use `await rlm.factory.start(path)` for a durable library run.

## Observe and interrupt

- `await rlm.factory.graph(rid)` reads the frozen machine, current nodes, active node IDs, last fired guards, usage and budget alongside Pylon's original `report`. With no argument it returns `{"runs": [...]}` in start order, including active and paused runs and up to 20 recent terminal runs. `runs()` lists the session history newest first.
- `await rlm.factory.watch(rid, timeout=10)` waits for the running state or node/instance shape to change, returning the graph plus `changed`. The timeout is in seconds and capped at 60. A settled run returns immediately. The daemon still owns the job after the wait ends.
- `await rlm.factory.status(rid)` marks unseen events delivered. Graph and watch reads preserve their stages. A driver stores 500 events with increasing sequence numbers across resumes. The normal window includes the latest 200. `compact=True` on graph or watch keeps the last 40 before removing captured answers and strips results and outputs from the report.
- A managed SDK run sends its parent one `factory-progress` inbox notification on retirement. Read it with `await rlm.inbox.read(inbox_class="factory-progress", sender=rid)`. A pending parent turn receives an inbox wake at a model boundary. An idle parent can start a new model turn. CLI and UI launches do not schedule this extra turn.
- `await rlm.factory.interrupt(rid, "operator hold")` records the reason and uses the same driver and child-tree cancellation as `stop(rid)`. Wait for `stopped` before `resume(rid)`. A restart can leave a stopped run with a driver-exit reason. Resume explicitly. Accepted outputs and completed foreach rows are reused. Work interrupted before a checkpoint can run again, so keep external writes idempotent.

## Persistence and limits

Kernel control uses `rlm.factory.control` for registry operations and runs. The driver receives its admitted spec, parameters, checkpoint and fingerprint over `rlm.factory.restore`. Each `rlm.factory.progress` batch commits node events alongside the new checkpoint. The final report records the verdict. The run exposes the terminal state after the driver retires. A captured answer begins as `arrived`, a successfully queued milestone is `shown`, and ordinary events begin as `recorded`. A status read moves only arrived and recorded events to `delivered`.

Runtime specs use session-local storage. Inline subagents can provide model and thinking settings. [Resident agents](local-factory.md#resident-agents) keep their managed driver running until stopped or a run limit is reached. Host watch states remain unsupported. Python source fingerprints cover the declared node files. Changes to imported helpers alone are outside this check. A resume of a paused budget allows progress past the specific limit that stopped the run.
