---
name: factory
description: Validate, run and inspect a reusable machine with parameters, parallel workers and typed outputs.
---
Use `rlm.factory.list()` to find a machine and `rlm.factory.validate(name, params=values)` to inspect its graph. Resolve missing inputs before execution. Inspect any Python code and workspace effects a machine requests.

For a foreground result, use `report = await rlm.factory.run(name, params=values)`. Check failed and skipped nodes before reporting success. Inside a machine worker, read `await rlm.factory.inputs()` and send the declared fields with `await rlm.factory.emit(**outputs)`.

When the user wants a background run and has enabled `/factory on`, start one with `await rlm.factory.start(name, params=values)`. Keep the run ID, check `await rlm.factory.status(run_id)` and inspect the graph using `await rlm.factory.graph(run_id)`. Resume a stopped run only after checking its last committed work and any partial external effects.
