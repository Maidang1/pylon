"""Run a local Prime format-1 machine in the current PTC session."""

from __future__ import annotations

import os
from dataclasses import asdict
from pathlib import Path
from time import monotonic

from .factory_files import publish
from .factory_graph import FactoryGraph, checked_outputs, render
from .factory_library import MachineLibrary
from .factory_legacy import resolve_subagents
from .factory_machine import Machine, MachineError, STATE_ID
from .factory_runs import FactoryRunsMixin, run_managed
from .factory_runtime import runtime_machine


class FactorySDK(FactoryRunsMixin):
    def __init__(self, rlm, rpc, *, workspace=None, home=None):
        self._rlm = rlm
        self._rpc = rpc
        self._library = MachineLibrary(workspace, home)

    def help(self) -> str:
        """Return a short authoring guide even when background runs are disabled."""
        return (
            "Inspect a library machine with rlm.factory.describe('builder'). "
            "Use rlm.factory.compile(path, params=values) to bind a directory without running it. "
            "Enable background runs with /factory on. Register a session spec with "
            "rlm.harness.create_factory('Review', 'Review files', id='review', "
            "dag={'nodes':[{'id':'check','subagent':{'prompt':'Review the changes'}}]}). "
            "Use machine={'states': [...], 'transitions': [...]} for guarded cycles and joins. "
            "await rlm.factory.graph('review') previews the stored spec. "
            "job = await rlm.factory.run('review') starts it. "
            "Use await rlm.factory.status(job['run_id']), graph, watch, stop or resume. "
            "await rlm.factory.run_machine(machine_dict) launches an inline spec. "
            "For a library name or path, run waits for completion and start returns a background job. "
            "In a child, await rlm.factory.inputs() and await rlm.factory.emit(port=value)."
        )

    def register(self, spec_id, *, machine=None, dag=None, description=None):
        """Register a session spec under a stable ID. Use rlm.harness.update_factory to replace it."""
        return self._rlm.harness.create_factory(spec_id, description or spec_id, id=spec_id, machine=machine, dag=dag)

    def _stored(self, ref):
        registry = getattr(self._rlm, "harness", None)
        if registry and isinstance(ref, str) and STATE_ID.fullmatch(ref):
            return registry.get("factory", ref)
        return None

    def list(self) -> dict:
        """List usable project and personal machines with discovery warnings."""
        return self._library.list()

    def describe(self, name: str) -> dict:
        """Inspect a library template, parameter declarations and source files without running it."""
        return self._library.describe(name)

    def compile(self, path: str | Path, *, params: dict | None = None) -> dict:
        """Bind parameters and return the canonical spec, as in the offline Factory compiler."""
        return self._library.compile(path, params=params)

    def validate(self, path: str | Path, *, params: dict | None = None) -> dict:
        """Inspect a machine by name or path. Pass params to check start-time bindings too."""
        entry = self._stored(path)
        machine = runtime_machine(entry.id, resolve_subagents(entry.spec, self._library.harness), self._library.workspace) if entry else self._library.load(path)
        if params is not None:
            machine.bind(params)
        return {
            "name": machine.name, "states": list(machine.states),
            "required_params": machine.required_params,
            "dependencies": {sid: sorted(deps) for sid, deps in machine.predecessors.items()},
            "routes": {sid: state.route for sid, state in machine.states.items() if state.route},
            "joins": {sid: state.join for sid, state in machine.states.items() if state.join and not state.extra_joins},
            "join_groups": {sid: state.join_groups for sid, state in machine.states.items() if state.extra_joins},
            "python": {sid: state.run for sid, state in machine.states.items() if state.kind == "python"},
            "state_limits": {
                sid: {"max_entries": state.max_entries, "retries": state.retries, "budget_seconds": state.budget_seconds,
                      "failure_policy": state.failure_policy or machine.failure_policy}
                for sid, state in machine.states.items()
            },
            "foreach": {sid: asdict(state.foreach) for sid, state in machine.states.items() if state.foreach},
            "limits": {"max_parallel": machine.max_parallel, "max_children": machine.max_children,
                       "max_transitions": machine.max_transitions, "budget_seconds": machine.budget_seconds},
        }

    async def _run_cli(self, request: dict) -> None:
        library = MachineLibrary(request.get("workspace"), request.get("home"))
        if request.get("run_id"):
            checkpoint, name = {}, request["path"]
            try:
                request = {**request, **await self._rpc.host_call_async("rlm.factory.restore", {})}
                checkpoint = request.get("checkpoint") or {}
                name = checkpoint.get("name", request["path"])
                if request.get("spec") is not None:
                    machine = runtime_machine(request["path"], request["spec"], library.workspace)
                else:
                    machine = library.load(request["path"])
                name = machine.name
                report = await run_managed(self, request, machine)
            except Exception as exc:
                report = {"name": name, "status": "failed", "reason": str(exc),
                          "children": checkpoint.get("children", 0),
                          "transitions": checkpoint.get("transitions", 0),
                          "states": checkpoint.get("states", {})}
        else:
            machine = library.load(request["path"])
            report = await self._run_machine(machine, request.get("params"))
        await self._rpc.host_call_async("rlm.factory.report", {"report": report})

    async def inputs(self) -> dict:
        """Read this factory child's bound inputs and parameters."""
        context = await self._rpc.host_call_async("rlm.factory.context", {})
        return context["inputs"]

    async def emit(self, **values) -> dict:
        """Copy file ports, publish one set of outputs and return the remaining obligations."""
        cwd = Path.cwd()
        context = await self._rpc.host_call_async("rlm.factory.context", {})
        if not values:
            raise MachineError("factory.emit needs at least one output")
        schema = context["outputs"]
        for name, value in values.items():
            if schema.get(name) == "file" and isinstance(value, os.PathLike):
                values[name] = os.fspath(value)
        checked_outputs(values, schema, complete=False, records=context.get("types"))
        await publish(self._rpc, values, schema, cwd)
        # rlm.factory is a property. Keep receipts on the child kernel's RLM object.
        owner = self._rlm if self._rlm is not None else self
        if not hasattr(owner, "_factory_accepted"):
            owner._factory_accepted = set()
        owner._factory_accepted.update(values)
        return {"accepted": list(values), "missing": [k for k in schema if k not in owner._factory_accepted]}

    async def run(self, path: str | Path | dict, *, name=None, params: dict | None = None) -> dict:
        """Start a stored or inline spec. Existing path/library calls still wait for the result."""
        if isinstance(path, dict):
            return await self.run_machine(path, name=name, params=params)
        if entry := self._stored(path):
            return await self._start_spec(entry.id, entry.spec, name, params)
        if name is not None:
            return await self.start(path, name=name, params=params)
        return await self._run_machine(self._library.load(path), params)

    async def _run_machine(self, machine: Machine, params, *, checkpoint=None, progress=None) -> dict:
        return await FactoryGraph(self._rlm, self._rpc, machine, params, checkpoint, progress, monotonic).run()
