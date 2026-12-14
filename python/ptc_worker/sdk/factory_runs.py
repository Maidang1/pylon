"""Durable background machine drivers. The daemon owns the runs across kernel resets."""

from __future__ import annotations

import asyncio
import hashlib
import json
import math
from dataclasses import asdict
from pathlib import Path
from time import monotonic

from .factory_machine import MachineError, text
from .factory_legacy import MarkdownMachine, resolve_subagents
from .factory_runtime import runtime_machine, snapshot, static_graph, structure


def fingerprint(machine):
    def convert(value):
        if isinstance(value, (set, frozenset)):
            return sorted(value)
        if isinstance(value, Path):
            return str(value)
        raise TypeError(f"Unsupported machine value {type(value).__name__}")

    definition = asdict(machine)
    definition.pop("templates", None)
    # Compiler bookkeeping must not invalidate existing execution checkpoints.
    definition.pop("declared_run")
    for state in definition["states"].values():
        state.pop("declared")
        if not state["extra_joins"]:
            state.pop("extra_joins")
        if not isinstance(machine, MarkdownMachine):
            for key in ("model", "thinking", "resident"):
                if not state[key]:
                    state.pop(key)
    data = json.dumps(definition, default=convert, sort_keys=True)
    digest = hashlib.sha256(data.encode())
    for state in machine.states.values():
        if state.kind == "python":
            source, _ = state.run.rsplit(":", 1)
            digest.update((machine.root / source).read_bytes())
    return digest.hexdigest()


def template_documents(machine, spec=None):
    """Capture only the loader's approved sources, never paths from node results."""
    spec = spec or {}
    inline = {s["id"]: s for s in spec.get("states") or spec.get("nodes") or []}
    files, bindings = {}, []
    remaining = 1024 * 1024
    for sid, state in machine.states.items():
        templates = machine.templates.get(sid, {})
        if isinstance(machine, MarkdownMachine):
            # v1 and inline specs describe a call into the workspace. They
            # don't authorize exporting the contents of that Python module.
            agent = inline.get(sid, {}).get("subagent", {})
            body = f"Runs {state.run} in the workspace." if state.kind == "python" else agent.get("prompt", state.prompt)
            templates = {f"MACHINE.md · {sid}": body}
        bindings.append({"state": sid, "paths": list(templates)})
        for path, source in templates.items():
            if path in files:
                continue
            data = source.encode("utf-8")
            preview = data[:min(128 * 1024, remaining)].decode("utf-8", "ignore")
            remaining -= len(preview.encode("utf-8"))
            files[path] = {"path": path, "text": preview, "truncated": preview != source}
    return {"files": list(files.values()), "state_files": bindings}


async def run_managed(sdk, request, machine):
    digest = fingerprint(machine)
    previous = request.get("fingerprint")
    if previous and previous != digest:
        raise ValueError("Factory machine changed since checkpoint. Restore it or start a new run.")
    dependencies = {k: sorted(v) for k, v in machine.predecessors.items()}
    graph = structure(machine)
    documents = template_documents(machine, request.get("spec"))

    async def progress(report, checkpoint):
        nonlocal documents
        events = checkpoint.pop("new_events", [])
        payload = {
            "report": report, "checkpoint": checkpoint, "fingerprint": digest,
            "dependencies": dependencies, "machine": graph, "events": events,
            "elapsed_ms": round(checkpoint["elapsed"] * 1000),
        }
        if documents is not None:
            payload["documents"] = documents
        await sdk._rpc.host_call_async("rlm.factory.progress", payload)
        documents = None

    return await sdk._run_machine(machine, request.get("params"),
                                  checkpoint=request.get("checkpoint"), progress=progress)


class FactoryRunsMixin:
    async def _control(self, action, **kwargs):
        result = await self._rpc.host_call_async("rlm.factory.control", {"action": action, **kwargs})
        return result["runs"] if action == "runs" else result["runs"][0]

    async def _start_spec(self, spec_id, spec, name, params):
        if params is not None:
            raise MachineError("Runtime specs carry bound values in spec.params. Pass params only to a machine directory")
        spec = resolve_subagents(spec, self._library.harness)
        machine = runtime_machine(spec_id, spec, self._library.workspace)
        if name is not None:
            text(name, "run name")
        return await self._control("start", path=spec_id, name=name, spec=spec, machine=structure(machine))

    async def start(self, path, *, name=None, params=None):
        """Validate a machine and start an independent daemon driver."""
        if isinstance(path, dict):
            return await self._start_spec("inline", path, name, params)
        if entry := self._stored(path):
            return await self._start_spec(entry.id, entry.spec, name, params)
        machine = self._library.load(path)
        machine.bind(params)
        if isinstance(machine, MarkdownMachine) and machine.bound_spec is not None:
            return await self._start_spec(machine.name, machine.bound_spec, name, None)
        if name is not None:
            text(name, "run name")
        return await self._control("start", path=str(path), params=params, name=name, machine=structure(machine))

    async def run_machine(self, path, *, name=None, params=None):
        """Launch a dynamic DAG, a machine dictionary, or an existing machine name/path."""
        return await self.start(path, name=name, params=params)

    async def runs(self):
        """List this session's background machines, newest first."""
        return await self._control("runs")

    async def status(self, run_id):
        return snapshot(await self._control("status", run_id=run_id))

    async def stop(self, run_id):
        return await self._control("stop", run_id=run_id)

    async def interrupt(self, run_id, reason):
        """Interrupt the driver and its children, preserving a reason and the last committed progress."""
        return await self._control("stop", run_id=run_id, reason=text(reason, "interrupt reason"))

    async def resume(self, run_id):
        return await self._control("resume", run_id=run_id)

    async def graph(self, run_id=None, *, compact=False):
        """Read a run, a stored spec, or all live runs and the latest 20 terminal runs."""
        if run_id is None:
            rows, terminal = [], 0
            for view in await self.runs():
                if view["state"] not in ("running", "stopping", "paused"):
                    terminal += 1
                    if terminal > 20:
                        continue
                rows.append(snapshot(view, compact=compact))
            return {"runs": rows[::-1]}
        if not _run_id(run_id) and (entry := self._stored(run_id)):
            machine = runtime_machine(entry.id, resolve_subagents(entry.spec, self._library.harness), self._library.workspace)
            return static_graph(entry.id, structure(machine))
        return snapshot(await self._control("graph", run_id=run_id), compact=compact)

    async def watch(self, run_id, timeout=0.0, *, compact=False):
        """Return a graph on change, terminal state, or expiry of the bounded wait."""
        if type(timeout) not in (int, float) or not math.isfinite(timeout) or timeout < 0:
            raise ValueError("timeout must be a non-negative number of seconds")
        deadline = monotonic() + min(timeout, 60)
        previous = None
        while True:
            view = await self._control("graph", run_id=run_id)
            version = _shape(view)
            remaining = deadline - monotonic()
            changed = previous is not None and previous != version
            if changed or view["state"] not in ("running", "stopping") or remaining <= 0:
                return {**snapshot(view, compact=compact), "changed": changed}
            previous = version
            await asyncio.sleep(min(remaining, 0.25))


def _run_id(ref):
    return isinstance(ref, str) and len(ref) == 32 and all(c in "0123456789abcdef" for c in ref)


def _shape(view):
    # Reading a ledger or publishing a notice must not satisfy a blocking watch.
    states = (view.get("report") or {}).get("states", {})
    return (view["state"], view["attempt"], tuple(
        (sid, row["status"], row.get("entries_used"), tuple(
            (item["status"], item.get("attempt"), item.get("id")) for item in row.get("instances", [row])
        )) for sid, row in states.items()
    ))
