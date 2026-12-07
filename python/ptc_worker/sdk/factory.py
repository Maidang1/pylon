"""Run a local Prime format-1 machine in the current PTC session."""

from __future__ import annotations

import json
import math
from pathlib import Path
from time import monotonic

from .factory_machine import PLACEHOLDER, MachineError, State, check_value, load_machine


def render(state: State, params, inputs):
    values = {**params, **inputs}
    displayed = {k: v if isinstance(v, str) else json.dumps(v, ensure_ascii=False) for k, v in values.items()}
    used = set()

    def substitute(match):
        name = match.group(1)
        used.add(name)
        return displayed[name]

    prompt = PLACEHOLDER.sub(substitute, state.prompt)
    extra = [f"- {key}: {displayed[key]}" for key in inputs if key not in used]
    if extra:
        prompt += "\n\n## Inputs\n" + "\n".join(extra)
    if state.outputs:
        ports = ", ".join(f"{key}: {kind}" for key, kind in state.outputs.items())
        prompt += ("\n\n## Outputs\nBefore finishing, call await rlm.factory.emit(port=value, ...) "
                   f"with the following required ports: {ports}. "
                   "await rlm.factory.inputs() returns your inputs and parameters.")
    return prompt


def checked_outputs(values, schema, *, complete):
    if not isinstance(values, dict):
        raise MachineError("outputs: expected a JSON object")
    for name, value in values.items():
        if name not in schema:
            raise MachineError(f"outputs.{name}: undeclared port")
        check_value(value, schema[name], f"outputs.{name}")
    if complete:
        missing = schema.keys() - values.keys()
        if missing:
            raise MachineError(f"outputs: missing {', '.join(sorted(missing))}")


class FactorySDK:
    def __init__(self, rlm, rpc):
        self._rlm = rlm
        self._rpc = rpc

    def validate(self, path: str | Path, *, params: dict | None = None) -> dict:
        """Inspect a machine without spawning. Pass params to check start-time bindings too."""
        machine = load_machine(path)
        if params is not None:
            machine.bind(params)
        return {
            "name": machine.name, "states": list(machine.states),
            "required_params": [name for name, spec in machine.params.items() if "default" not in spec],
            "dependencies": {sid: sorted(deps) for sid, deps in machine.predecessors.items()},
            "limits": {"max_parallel": machine.max_parallel, "max_children": machine.max_children,
                       "max_transitions": machine.max_transitions, "budget_seconds": machine.budget_seconds},
        }

    async def _run_cli(self, request: dict) -> None:
        report = await self.run(request["path"], params=request.get("params"))
        await self._rpc.host_call_async("rlm.factory.report", {"report": report})

    async def inputs(self) -> dict:
        """Read this factory child's bound inputs and parameters."""
        context = await self._rpc.host_call_async("rlm.factory.context", {})
        return context["inputs"]

    async def emit(self, **values) -> None:
        """Type-check and set the named outputs. Later emits replace those fields."""
        context = await self._rpc.host_call_async("rlm.factory.context", {})
        checked_outputs(values, context["outputs"], complete=False)
        await self._rpc.host_call_async("rlm.factory.emit", {"values": values})

    async def run(self, path: str | Path, *, params: dict | None = None) -> dict:
        """Run to completion or the first failure/budget stop. Return every started child id."""
        machine = load_machine(path)
        params = machine.bind(params)
        rows = {sid: {"status": "pending"} for sid in machine.states}
        active = {}  # daemon task id -> state id
        done = set()
        prompted = set()
        children = transitions = 0
        deadline = monotonic() + machine.budget_seconds if machine.budget_seconds is not None else None

        def report(status, reason=None):
            return {"name": machine.name, "status": status, "reason": reason,
                    "children": children, "transitions": transitions, "states": rows}

        while len(done) < len(rows):
            for sid, state in machine.states.items():
                if len(active) >= machine.max_parallel:
                    break
                if rows[sid]["status"] != "pending" or not machine.predecessors[sid] <= done:
                    continue
                if deadline is not None and monotonic() >= deadline:
                    return report("budget_exceeded", "run.budget")
                if children >= machine.max_children:
                    return report("budget_exceeded", "run.max_children")
                if not state.entry and transitions >= machine.max_transitions:
                    return report("budget_exceeded", "run.max_transitions")

                inputs = {}
                for name, source in state.inputs.items():
                    producer, port = source.split(".")
                    inputs[name] = rows[producer]["outputs"][port]
                context = {"inputs": {**params, **inputs}, "outputs": state.outputs}
                try:
                    handle = await self._rlm.spawn(render(state, params, inputs), name=state.label,
                                                   _factory_context=context)
                except RuntimeError as exc:
                    rows[sid].update(status="failed", error=str(exc))
                    return report("failed", f"{sid}: {exc}")
                children += 1
                transitions += int(not state.entry)
                active[handle["id"]] = sid
                rows[sid].update(status="active", id=handle["id"], session_id=handle["session_id"])

            timeout_ms = 250
            if deadline is not None:
                remaining = deadline - monotonic()
                if remaining <= 0:
                    return report("budget_exceeded", "run.budget")
                timeout_ms = min(timeout_ms, math.ceil(remaining * 1000))
            snapshot = await self._rlm.collect(list(active), timeout_ms=timeout_ms)
            if deadline is not None and monotonic() >= deadline:
                return report("budget_exceeded", "run.budget")
            for child in snapshot:
                if child["status"] in ("queued", "running"):
                    continue
                task_id = child["id"]
                sid = active[task_id]
                row = rows[sid]
                row["result"] = child["result"]
                if not child["ok"]:
                    row.update(status=child["status"])
                    return report("failed", f"{sid}: child {child['status']}")
                schema = machine.states[sid].outputs
                outputs = await self._rpc.host_call_async("rlm.factory.outputs", {"id": task_id}) if schema else {}
                try:
                    checked_outputs(outputs, schema, complete=True)
                except MachineError as exc:
                    if sid not in prompted and deadline is not None and monotonic() >= deadline:
                        return report("budget_exceeded", "run.budget")
                    if sid not in prompted:
                        prompted.add(sid)
                        await self._rlm.send(task_id, f"{exc}. Use await rlm.factory.emit(...) to complete the declared outputs.")
                        continue
                    row.update(status="failed", error=str(exc))
                    return report("failed", f"{sid}: {exc}")
                row.update(status="done", outputs=outputs)
                done.add(sid)
                del active[task_id]

        return report("done")
