"""Session-local Factory specs and the graph shared by saved and inline machines."""

from __future__ import annotations

from dataclasses import asdict, dataclass, replace
from graphlib import CycleError, TopologicalSorter
from uuid import uuid4

from .factory_compile import _transitions
from .factory_legacy import MarkdownState, load_markdown
from .factory_machine import MachineError, STATE_ID, check_value, table, text
from .factory_markdown import MachineMd
from .factory_spec import machine_form


def spec_arguments(dag, machine):
    if (dag is None) == (machine is None):
        raise MachineError("Pass exactly one of dag or machine")
    key, spec = ("dag", dag) if dag is not None else ("machine", machine)
    check_value(spec, "json", key)
    if ("nodes" if key == "dag" else "states") not in table(spec, key):
        raise MachineError(f"{key} requires {'nodes' if key == 'dag' else 'states'}")
    canonical = machine_form(spec)
    if key == "dag":
        order = TopologicalSorter()
        for edge in canonical["transitions"]:
            sources = edge["from"]
            order.add(edge["to"], *(sources if isinstance(sources, list) else [sources]))
        try:
            order.prepare()
        except CycleError as exc:
            raise MachineError(f"dag contains a cycle: {' -> '.join(exc.args[1])}") from exc
    return {key: spec}


def runtime_machine(spec_id, spec, workspace):
    """Revalidate the exact launch snapshot, including Python path and callable checks."""
    if not isinstance(spec, dict):
        raise MachineError("A runtime machine must be a JSON object")
    spec_arguments(spec if "nodes" in spec else None, None if "nodes" in spec else spec)
    md = MachineMd(spec_id, "Runtime factory", "1", "", spec, b"")
    machine = load_markdown(md, workspace)
    return machine


@dataclass
class FactoryEntry:
    id: str
    title: str
    content: str
    path: str
    arguments: dict
    metadata: dict
    version: int = 1
    kind: str = "factory"
    scope: str = "local"

    @property
    def spec(self):
        return next(iter(self.arguments.values()))


class FactoryRegistry:
    """The local Factory portion of rlm.harness. Storage belongs to the root session."""

    def _spec_call(self, action, **kwargs):
        return self._rpc.host_call_sync("rlm.factory.control", {"action": "spec_" + action, **kwargs})

    def _store(self, action, entry):
        if not STATE_ID.fullmatch(text(entry.id, "id")) or entry.id.endswith("-"):
            raise MachineError("factory id must be 1..64 lowercase letters, digits or hyphens")
        text(entry.title, "title")
        text(entry.content, "content")
        text(entry.path, "path")
        check_value(table(entry.metadata, "metadata"), "json", "metadata")
        return FactoryEntry(**self._spec_call(action, id=entry.id, entry=asdict(entry)))

    def create_factory(self, title, content, *, id=None, path="general", dag=None, machine=None, metadata=None):
        """Store a validated DAG or machine for this session, without running project code."""
        arguments = spec_arguments(dag, machine)
        return self._store("create", FactoryEntry(id if id is not None else str(uuid4()), title, content,
                                                  path, arguments, {} if metadata is None else metadata))

    def update_factory(self, id, title, content, *, path=None, dag=None, machine=None, metadata=None):
        previous = self.get("factory", id)
        if previous is None:
            raise MachineError(f"unknown factory spec {id!r}")
        arguments = previous.arguments if dag is None and machine is None else spec_arguments(dag, machine)
        return self._store("update", replace(previous, title=title, content=content, arguments=arguments,
                                             metadata=previous.metadata if metadata is None else metadata,
                                             path=previous.path if path is None else path, version=previous.version + 1))

    def get(self, kind, id):
        if kind != "factory":
            raise ValueError("Only local factory entries are available")
        row = self._spec_call("get", id=id)
        return FactoryEntry(**row) if row is not None else None

    def list(self, kind="factory"):
        if kind != "factory":
            raise ValueError("Only local factory entries are available")
        return [FactoryEntry(**row) for row in self._spec_call("list")]

    def delete_factory(self, id):
        return self._spec_call("delete", id=id)


def structure(machine):
    """Keep prompts, parameter values and code out of the monitor's static graph."""
    run = {"max_parallel": machine.max_parallel, "max_transitions": machine.max_transitions,
           "max_children": machine.max_children, "failure_policy": machine.failure_policy}
    if machine.budget_seconds:
        run["budget_ms"] = round(machine.budget_seconds * 1000)
    states, edges = [], []
    for sid, state in machine.states.items():
        row = {"id": sid, "entry": state.entry, "lifecycle": "resident" if state.resident else "task",
               "max_entries": state.max_entries, "retries": state.retries, "kind": state.kind}
        if state.kind == "python":
            row["python"] = state.run
        else:
            row["subagent"] = state.label
        if state.model:
            row["model"] = state.model
        if state.foreach:
            row["foreach"] = asdict(state.foreach)
        if isinstance(state, MarkdownState):
            for guard, target in state.guards:
                edge = {"from": sid, "to": target}
                if guard is not None:
                    edge["when"] = guard
                edges.append(edge)
        states.append(row)
    edges.extend(_transitions(machine))
    for edge in edges:
        edge["on"] = "settled"
    return {"order": list(machine.states), "states": states, "transitions": edges, "run": run}


def static_graph(spec_id, machine):
    return {"spec_id": spec_id, "run_id": None, "name": None, "state": None, "pause_reason": None,
            "elapsed_ms": 0, "machine": machine, "nodes": [], "active_nodes": [], "last_fired": [],
            "events": [], "usage": None, "budget": {"limit_ms": machine["run"].get("budget_ms"), "consumed_ms": 0}}


def _compact(row):
    row.pop("outputs", None)
    row.pop("result", None)
    for key in ("instances", "history", "attempts"):
        for item in row.get(key, []):
            _compact(item)


def snapshot(view, *, compact=False):
    """Overlay a daemon view without consulting today's project files or spec registry."""
    report = view.get("report") or {}
    machine = view.get("machine") or {}
    limits = machine.get("run", {})
    events = view.get("events", [])
    nodes, active, last_fired = [], [], []
    running = 0
    for sid, row in report.get("states", {}).items():
        if compact:
            _compact(row)
        if view["state"] in ("running", "stopping"):
            count = sum(item["status"] in ("active", "resident") for item in row.get("instances", [row]))
            running += count
            if count:
                active.append(sid)
        node = {"id": sid, "entries_used": row.get("entries_used", 0), "status": row["status"]}
        for key in ("instances", "error", "attempt", "session_id", "foreach"):
            if key in row:
                node[key] = row[key]
        if row.get("result"):
            node["answer_preview"] = row["result"][:240]
        nodes.append(node)
    for event in reversed(events):
        if event["kind"] == "transition_fired":
            edge = {key: event.get(key) for key in ("from", "to", "when")}
            if not any(all(previous[k] == v for k, v in edge.items()) for previous in last_fired):
                last_fired.append({**edge, "seq": event["seq"]})
                if len(last_fired) == 10:
                    break
    if compact:
        events = [e for e in events[-40:] if e["kind"] != "answer_captured"]
    return {**view, "nodes": nodes, "active_nodes": active, "last_fired": last_fired, "events": events,
            "pause_reason": view.get("reason") if view["state"] == "paused" else None,
            "usage": {"spawns": report.get("children", 0), "settled": view.get("settled", 0),
                      "running": running, "max_parallel": limits.get("max_parallel"),
                      "max_children": limits.get("max_children"), "transitions_fired": report.get("transitions", 0)},
            "budget": {"limit_ms": limits.get("budget_ms"), "consumed_ms": view.get("elapsed_ms", 0)}}
