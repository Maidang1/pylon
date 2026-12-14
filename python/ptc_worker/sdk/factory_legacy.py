"""Bind v1 role references and inline states without rewriting the source file."""

from __future__ import annotations

import json
import operator
import re
from dataclasses import dataclass, field
from pathlib import Path

from .factory_machine import Foreach, Machine, MachineError, State, check_python
from .factory_markdown import MachineMd
from .factory_spec import emit_schema, machine_form


def passes(guard, outputs):
    if guard is None:
        return True
    if guard["output"] not in outputs:
        return False
    value = outputs[guard["output"]]
    if guard.get("path"):
        for part in guard["path"].split("."):
            if not isinstance(value, dict) or part not in value:
                return False
            value = value[part]
    op, expected = guard["op"], guard.get("value")
    if op == "exists":
        return True
    if op == "contains":
        if isinstance(value, str):
            return all(isinstance(item, str) and item in value for item in expected)
        return isinstance(value, list) and all(item in value for item in expected)
    if op in ("eq", "ne"):
        equal = isinstance(value, bool) == isinstance(expected, bool) and value == expected
        return equal if op == "eq" else not equal
    compare = {"lt": operator.lt, "lte": operator.le, "gt": operator.gt, "gte": operator.ge}
    return type(value) in (float, int) and compare[op](value, expected)


def _objects(answer):
    for body in reversed(re.findall(r"```json\s*(.*?)```", answer, re.I | re.S)):
        try:
            obj = json.loads(body)
        except ValueError:
            continue
        if isinstance(obj, dict):
            yield obj
    decoder = json.JSONDecoder()
    for match in re.finditer(r'\{\s*"', answer):
        try:
            obj, end = decoder.raw_decode(answer, match.start())
        except ValueError:
            continue
        if not re.search(r"""[\w"'{}\[\]\\]""", answer[end:]):
            yield obj
            break


@dataclass
class MarkdownState(State):
    guards: list = field(default_factory=list)
    capture_answer: bool = True

    def capture(self, answer):
        values = {key: answer for key, kind in self.outputs.items() if kind == "text"}
        missing = self.outputs.keys() - values.keys()
        if missing:
            for obj in _objects(answer):
                for key in missing.intersection(obj):
                    values[key] = obj[key]
                    missing.remove(key)
                if not missing:
                    break
        if missing:
            raise MachineError(f"no JSON object containing output {min(missing)!r} in the upstream answer")
        return values


@dataclass
class MarkdownMachine(Machine):
    values: dict = field(default_factory=dict)
    bound_spec: dict | None = None

    def bind(self, given):
        if given is not None and given != {}:
            raise MachineError(f"{self.name} is a MACHINE.md machine, which takes no parameters")
        return self.values


def resolve_subagents(spec, harness):
    """Snapshot role prompts before admission, while the owner's session is available."""
    if not isinstance(spec, dict):
        raise MachineError("A runtime machine must be a JSON object")
    key = "nodes" if "nodes" in spec else "states"
    items = spec.get(key)
    if not isinstance(items, list) or not any(isinstance(item, dict) and isinstance(item.get("subagent"), str) for item in items):
        return spec
    machine_form(spec)
    if harness is None:
        raise MachineError("Harness subagent references require an active session. Run with rlm.factory or inline the prompt.")
    rows, errors = [], []
    for state in items:
        ref = state.get("subagent")
        if not isinstance(ref, str):
            rows.append(state)
            continue
        entry = harness.get("subagent", ref)
        if entry is None:
            scope, sep, title = ref.partition(":")
            if not sep or scope not in ("local", "global"):
                title, scope = ref, "local"
            entry = next((e for e in harness.list("subagent", global_=scope == "global") if e.title == title), None)
        if entry is None:
            errors.append(f"state {state['id']!r} references unknown subagent {ref!r}")
            continue
        settings = {k: entry.metadata[k] for k in ("model", "thinking") if entry.metadata.get(k) is not None}
        rows.append({**state, "subagent": {"prompt": entry.content, **settings}})
    if errors:
        raise MachineError("\n".join(errors))
    return {**spec, key: rows}


def load_markdown(md: MachineMd, workspace: Path, harness=None):
    resolved = resolve_subagents(md.spec, harness)
    spec = machine_form(resolved)
    run = spec["run"]
    states, parents, records = {}, {}, {}
    for raw in spec["states"]:
        sid = raw["id"]
        agent = raw.get("subagent", {})
        inputs = {p["name"]: p["from"] + ("?" if p.get("optional") else "") for p in raw.get("inputs") or []}
        outputs = {p["name"]: p["type"] for p in raw.get("outputs") or []}
        if "emit" in raw:
            outputs, fields = emit_schema(raw)
            for name, slots in fields.items():
                if name in records and records[name] != slots:
                    raise MachineError(f"state {sid} emit: conflicting record {name!r}")
                records[name] = slots
        prompt = agent.get("prompt", "")
        names = inputs.keys() | spec["params"].keys()
        if names:
            pattern = "|".join(re.escape("{" + key + "}") for key in names)
            prompt = re.sub(pattern, lambda m: "{" + m[0] + "}", prompt)
        group = raw.get("foreach")
        state = MarkdownState(
            label=agent.get("name") or sid, prompt=prompt, entry=raw.get("entry", False),
            next=[], join=[], inputs=inputs, outputs=outputs, model=agent.get("model"), thinking=agent.get("thinking"),
            foreach=Foreach(group["over"], group["max"]) if group else None,
            retries=raw.get("retries", 0), max_entries=raw.get("max_entries", 1),
            budget_seconds=raw.get("budget_ms", 0) / 1000 or None, failure_policy=raw.get("failure_policy"),
            resident=raw.get("lifecycle") == "resident", capture_answer="emit" not in raw,
        )
        if "python" in raw:
            call = raw["python"]
            module = Path(call.get("path", workspace)) / (call["import"].replace(".", "/") + ".py")
            if not module.resolve().is_relative_to(workspace.resolve()):
                raise MachineError(f"state {sid}: python module must be inside the workspace")
            state.run = f"{module.resolve().relative_to(workspace.resolve())}:{call['callable']}"
            state.kind = "python"
            check_python(workspace.resolve(), state.run, f"state {sid}")
        states[sid] = state
        parents[sid] = set()
    for edge in spec["transitions"]:
        source, target = edge["from"], edge["to"]
        if isinstance(source, list):
            if states[target].join:
                states[target].extra_joins.append(source)
            else:
                states[target].join = source
            parents[target].update(source)
        else:
            parents[target].add(source)
            states[source].guards.append((edge.get("when"), target))
    return MarkdownMachine(
        bound_spec=resolved if resolved is not md.spec else None,
        name=md.name, description=md.description, author=md.author, version=md.version,
        states=states, predecessors=parents, params={}, values=spec["params"], root=workspace.resolve(),
        max_parallel=run.get("max_parallel", 8), max_children=run.get("max_children", 10000),
        max_transitions=run.get("max_transitions", min(10000, len(states) * 10)),
        budget_seconds=run.get("budget_ms", 0) / 1000 or None, types=records,
        failure_policy=run.get("failure_policy", "escalate"),
    )
