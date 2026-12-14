"""Check the v1 machine-spec data model and lower DAG dependencies to transitions."""

from __future__ import annotations

import re

from .factory_machine import (IDENTIFIER, STATE_ID, MachineError, file_field, identifier, integer, policy,
                              port_type, record_types, table, text)


def _items(obj, key, at):
    items = obj.get(key)
    if items is None:
        return []
    if not isinstance(items, list):
        raise MachineError(f"{at} {key} must be a list")
    return items


def _limits(obj, at, **bounds):
    for key, cap in bounds.items():
        if key in obj:
            integer(obj[key], f"{at} {key}", cap)
    if "budget_ms" in obj:
        integer(obj["budget_ms"], f"{at} budget_ms")
    if "failure_policy" in obj:
        policy(obj["failure_policy"], f"{at} failure_policy")


def _ports(state, key):
    at = f"state {state['id']}"
    types = {}
    for i, port in enumerate(_items(state, key, at)):
        table(port, f"{at} {key}[{i}]")
        name = text(port.get("name"), f"{at} {key}[{i}] name")
        if name in types:
            raise MachineError(f"{at} declares duplicate {key} name {name!r}")
        if port.get("type") not in ("text", "json"):
            raise MachineError(f"{at} {key} {name!r} type must be 'text' or 'json'")
        types[name] = port["type"]
    return types


def emit_schema(state):
    """Rebuild the typed ports and ordered record fields of a canonical emit contract."""
    at = f"state {state['id']} emit"
    contract = table(state["emit"], at, {"outputs", "records"})
    records = {}
    for name, pairs in table(contract.get("records", {}), f"{at}.records").items():
        fields = {}
        if not isinstance(pairs, list):
            raise MachineError(f"{at}.records.{name}: expected [field, type] pairs")
        for pair in pairs:
            if not isinstance(pair, list) or len(pair) != 2 or not isinstance(pair[0], str):
                raise MachineError(f"{at}.records.{name}: expected [field, type] pairs")
            key, spec = pair
            if key in fields:
                raise MachineError(f"{at}.records.{name}: duplicate field {key!r}")
            fields[key] = spec
        records[name] = fields
    record_types(records)
    outputs = {}
    for item in contract["outputs"]:
        table(item, at, {"name", "type"})
        name = text(item.get("name"), f"{at}.name")
        identifier(name, at)
        if name in outputs:
            raise MachineError(f"{at}: duplicate output {name!r}")
        kind = port_type(item.get("type"), f"{at}.{name}", records)
        if kind == "file" and "python" in state:
            raise MachineError(f"{at}.{name}: a python state cannot return a file output")
        if kind != "file" and file_field(kind, records, name):
            raise MachineError(f"{at}.{name}: nested file outputs are unsupported")
        outputs[name] = kind
    wire = {p["name"]: p["type"] for p in state.get("outputs") or []}
    if wire != {k: "text" if v == "text" else "json" for k, v in outputs.items()}:
        raise MachineError(f"{at}: output names and text/json kinds must match the declared ports")
    return outputs, records


def _check_work(state, names):
    at = f"state {state['id']}"
    if state.get("wait") is not None:
        raise MachineError(f"{at}: wait states require the watch host handlers")
    if state.get("lifecycle", "task") not in ("task", "resident"):
        raise MachineError(f"{at} lifecycle must be 'task' or 'resident'")
    if state.get("lifecycle") == "resident" and (
        state.get("retries") or state.get("outputs") or state.get("foreach") is not None or "python" in state
    ):
        raise MachineError(f"resident {at} cannot use retries, outputs, foreach or python")
    if "emit" in state:
        contract = table(state["emit"], f"{at} emit")
        if not isinstance(contract.get("outputs"), list):
            raise MachineError(f"{at} emit must have an outputs list")
    if "python" in state:
        if "subagent" in state or "foreach" in state:
            raise MachineError(f"python {at} cannot declare subagent or foreach")
        call = table(state["python"], f"{at} python")
        for key in ("import", "callable"):
            text(call.get(key), f"{at} python {key}")
        if "path" in call and not text(call["path"], f"{at} python path").startswith("/"):
            raise MachineError(f"{at} python path must be an absolute directory")
        return
    agent = state.get("subagent")
    if isinstance(agent, str) and agent:
        return  # resolved in the owning session before admission
    if not isinstance(agent, dict):
        raise MachineError(f"{at} requires a subagent or python state")
    text(agent.get("prompt"), f"{at} inline subagent prompt")
    for key in ("name", "model", "thinking"):
        if agent.get(key) is not None:
            text(agent[key], f"{at} inline subagent {key}")
    if agent.get("name"):
        name = agent["name"].strip()
        if len(name) > 64:
            raise MachineError(f"{at} subagent name exceeds 64 characters")
        for other in names:
            base, full = sorted((name, other), key=len)
            if full == base or re.fullmatch(re.escape(base) + r"(?:-(?:i0*[1-9][0-9]*|a0*(?:[2-9]|[1-9][0-9]+)))+", full):
                raise MachineError(f"{at} subagent name {name!r} collides with {other!r}")
        names.add(name)


def _check_guard(guard, outputs, at):
    table(guard, at)
    port = text(guard.get("output"), f"{at}.output")
    if port not in outputs:
        raise MachineError(f"{at}.output {port!r} is not a declared output")
    if guard.get("path") is not None:
        text(guard["path"], f"{at}.path")
        if outputs[port] != "json":
            raise MachineError(f"{at}.path requires a json output")
    op, value = guard.get("op"), guard.get("value")
    if op not in ("eq", "ne", "gt", "gte", "lt", "lte", "exists", "contains"):
        raise MachineError(f"{at}.op: unknown comparison {op!r}")
    if op in ("gt", "gte", "lt", "lte") and type(value) not in (int, float):
        raise MachineError(f"{at}.{op} requires a numeric value")
    if op in ("eq", "ne") and isinstance(value, (dict, list)):
        raise MachineError(f"{at}.{op} requires a scalar value")
    if op == "contains" and (not isinstance(value, list) or not value):
        raise MachineError(f"{at}.contains requires a non-empty list")


def _check_edges(edges, states, outputs):
    for i, edge in enumerate(edges):
        at = f"transitions[{i}]"
        table(edge, at)
        src = edge.get("from")
        sources = src if isinstance(src, list) else [src]
        if not sources or not all(isinstance(s, str) and s in states for s in sources):
            raise MachineError(f"{at} references unknown from-state {src!r}")
        if len(set(sources)) != len(sources):
            raise MachineError(f"{at} from must not repeat a state")
        if any(states[s].get("lifecycle") == "resident" for s in sources):
            raise MachineError(f"{at} cannot leave a resident state")
        if text(edge.get("to"), f"{at}.to") not in states:
            raise MachineError(f"{at} references unknown to-state {edge['to']!r}")
        if edge.get("on", "settled") != "settled":
            raise MachineError(f"{at} on must be 'settled'")
        if edge.get("when") is not None:
            if isinstance(src, list):
                raise MachineError(f"{at} join cannot carry a when guard")
            _check_guard(edge["when"], outputs[src], f"{at}.when")


def machine_form(spec: dict) -> dict:
    """Validate without executing anything. The caller retains the original for export."""
    table(spec, "machine-spec")
    dag = "nodes" in spec
    if dag and ("states" in spec or "transitions" in spec):
        raise MachineError("pass either dag or machine form, not both")
    run = {} if spec.get("run") is None else table(spec["run"], "run")
    _limits(run, "run", max_parallel=64, max_transitions=10000, max_children=1000000)
    params = {} if spec.get("params") is None else table(spec["params"], "params")
    if not all(IDENTIFIER.fullmatch(k) for k in params):
        raise MachineError("params must be keyed by lowercase identifiers")
    items = _items(spec, "nodes" if dag else "states", "machine-spec")
    if not 1 <= len(items) <= 1024:
        raise MachineError("machine-spec must declare 1..1024 states or nodes")
    states, outputs, names = {}, {}, set()
    for i, item in enumerate(items):
        state = dict(table(item, f"state[{i}]"))
        sid = text(state.get("id"), f"state[{i}].id")
        if not STATE_ID.fullmatch(sid) or sid in states:
            raise MachineError(f"invalid or duplicate state id {sid!r}")
        _check_work(state, names)
        _limits(state, f"state {sid}", max_entries=1000000)
        if "budget_ms" in run and state.get("budget_ms", 0) > run["budget_ms"]:
            raise MachineError(f"state {sid} budget_ms exceeds the run budget_ms")
        retries = state.get("retries", 0)
        if type(retries) is not int or not 0 <= retries <= 10:
            raise MachineError(f"state {sid} retries must be an integer between 0 and 10")
        outputs[sid] = _ports(state, "outputs")
        states[sid] = state

    edges = _items(spec, "transitions", "machine-spec")
    for sid, state in states.items():
        at = f"state {sid}"
        inputs = _ports(state, "inputs")
        deps = []
        if dag:
            for dep in _items(state, "depends_on", at):
                if not isinstance(dep, str) or dep not in states or dep == sid:
                    raise MachineError(f"{at} invalid dependency {dep!r}")
                deps.append(dep)
            state.pop("depends_on", None)
        for port in state.get("inputs") or []:
            name = port["name"]
            if name in params:
                raise MachineError(f"{at} input {name!r} is also a param")
            source = text(port.get("from"), f"{at} input {name!r} from")
            producer, _, output = source.partition(".")
            if outputs.get(producer, {}).get(output) != port["type"]:
                raise MachineError(f"{at} input {name!r} needs a matching {port['type']} output at {source!r}")
            if port.get("optional") is not None and type(port["optional"]) is not bool:
                raise MachineError(f"{at} input {name!r} optional must be a boolean")
            if not port.get("optional") and (producer == sid or (not dag and state.get("entry"))):
                raise MachineError(f"{at} input {name!r} must be optional on first entry")
            deps.append(producer)
        if state.get("foreach") is not None:
            group = table(state["foreach"], f"{at} foreach")
            integer(group.get("max"), f"{at} foreach.max", 256)
            over = text(group.get("over"), f"{at} foreach.over")
            if inputs.get(over) != "json":
                raise MachineError(f"{at} foreach.over must name a json input")
        if dag:
            deps = list(dict.fromkeys(deps))
            state.update(entry=not deps, max_entries=1)
            if deps:
                edges.append({"from": deps[0] if len(deps) == 1 else deps, "to": sid})
        if type(state.get("entry", False)) is not bool:
            raise MachineError(f"{at} entry must be a boolean")
    if not any(state.get("entry") for state in states.values()):
        raise MachineError("factory machine requires at least one entry state")
    _check_edges(edges, states, outputs)
    return {"run": run, "params": params, "states": list(states.values()), "transitions": edges}
