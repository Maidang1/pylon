"""Compile a checked directory into the Prime executor's JSON machine form."""

from __future__ import annotations

import json
from dataclasses import asdict
from pathlib import Path

from .factory_machine import Machine, MachineError, PLACEHOLDER, enum_values


def parse_bindings(machine: Machine, args: list[str], workspace: Path):
    given = {}
    for arg in args:
        name, sep, raw = arg.partition("=")
        if not sep or not name:
            raise MachineError(f"--param {arg!r} must be name=value")
        if name in given:
            raise MachineError(f"--param {name} is given twice")
        if raw.startswith("@"):
            source = raw[1:]
            try:
                raw = (workspace / Path(source).expanduser()).read_bytes().decode("utf-8")
            except (OSError, UnicodeError) as exc:
                raise MachineError(f"--param {name}: cannot read {source}: {exc}") from exc
        kind = machine.params.get(name, {}).get("type", "text")
        if kind not in ("text", "file"):
            try:
                raw = json.loads(raw)
            except json.JSONDecodeError:
                pass  # unquoted enum word
        given[name] = raw
    return given


def _describe(kind):
    basic = {"text": "text", "int": "an integer", "float": "a number", "bool": "true or false",
             "file": "a file path", "json": "any JSON value"}
    if kind.startswith("enum("):
        return "one of " + " | ".join(enum_values(kind))
    if kind.startswith("list["):
        item = kind[5:-1].strip()
        labels = {"text": "strings", "int": "integers", "float": "numbers", "bool": "booleans",
                  "file": "file paths", "json": "JSON values"}
        if item.startswith(("enum(", "list[")):
            return "a list; each item is " + _describe(item)
        return "a list of " + labels.get(item, f"{item} objects")
    return basic.get(kind, f"a {kind}")


def _contract(outputs, types):
    records = {}

    def include(kind):
        kind = kind.removesuffix("?")
        while kind.startswith("list["):
            kind = kind[5:-1].strip()
        if kind in types and kind not in records:
            records[kind] = [[key, slot] for key, slot in types[kind].items()]
            for field in types[kind].values():
                include(field)

    for kind in outputs.values():
        include(kind)
    return {"outputs": [{"name": key, "type": kind} for key, kind in outputs.items()], "records": records}


def instructions(outputs, inputs, records):
    """The exact generated suffix is also recognized by the v1 converter."""
    result = ""
    if outputs:
        args = ", ".join(f"{key}=..." for key in outputs)
        result += ("\n\n## Outputs\n\nBefore you finish, hand back your outputs from your Python REPL:\n\n"
                   f"    await rlm.factory.emit({args})\n\n")
        for key, kind in outputs.items():
            result += f"- `{key}`: {_describe(kind)}\n"
        for record, fields in records.items():
            result += f"\nA {record} is an object with these fields:\n"
            for name, kind in fields:
                optional = " (optional)" if kind.endswith("?") else ""
                result += f"  - `{name}`: {_describe(kind.removesuffix('?'))}{optional}\n"
        result += ("\nThe call checks every value and raises with the exact field when one is wrong; "
                   "fix it and call again. Each call sets the outputs it names, and a later call replaces them. "
                   "A file output takes a path, and the file is copied when you emit it.")
    if inputs:
        result += (" " if outputs else "\n\n## Inputs\n\n")
        result += "Your inputs, as typed values, are `await rlm.factory.inputs()`."
    return result


def _port(kind):
    return "text" if kind == "text" else "json"


def _compile_state(machine, sid, state):
    result = {"id": sid}
    if state.entry:
        result["entry"] = True
    contract = _contract(state.outputs, machine.types)
    if state.kind == "python":
        file, function = state.run.rsplit(":", 1)
        path = machine.root / file
        result["python"] = {"import": path.stem, "callable": function, "path": str(path.parent)}
    else:
        prompt = state.prompt + instructions(state.outputs, state.inputs, contract["records"])
        agent = {"prompt": PLACEHOLDER.sub(r"{\1}", prompt)}
        if "agent.name" in state.declared:
            agent["name"] = state.label
        if state.model:
            agent["model"] = state.model
        if state.thinking:
            agent["thinking"] = state.thinking
        result["subagent"] = agent
    if state.inputs:
        inputs = []
        for name, source in state.inputs.items():
            ref = source.removesuffix("?")
            producer, port = ref.split(".")
            kind = _port(machine.states[producer].outputs[port])
            binding = {"name": name, "type": kind, "from": ref}
            if source.endswith("?"):
                binding["optional"] = True
            inputs.append(binding)
        result["inputs"] = inputs
    if state.outputs:
        result["outputs"] = [{"name": k, "type": _port(v)} for k, v in state.outputs.items()]
    result["emit"] = contract
    for key in ("max_entries", "retries", "failure_policy"):
        if key in state.declared:
            result[key] = getattr(state, key)
    if state.budget_seconds:
        result["budget_ms"] = state.budget_seconds * 1000
    if state.foreach:
        result["foreach"] = asdict(state.foreach)
    if state.resident:
        result["lifecycle"] = "resident"
    return result


def _transitions(machine):
    for sid, state in machine.states.items():
        for target in state.next:
            if sid not in machine.states[target].join:
                yield {"from": sid, "to": target}
        if state.route:
            port, dot, key = state.route["on"].partition(".")
            kind = state.outputs[port]
            if dot:
                kind = machine.types[kind][key]
            values = [True, False] if kind == "bool" else enum_values(kind)
            for value in values:
                guard = {"output": port, "op": "eq", "value": value}
                if dot:
                    guard["path"] = key
                yield {"from": sid, "to": state.route[str(value).lower()], "when": guard}
        for group in state.join_groups:
            yield {"from": group, "to": sid}


def _assemble(machine, params):
    # Keep explicit defaults, but never inject local runtime limits into the wire spec.
    run = {key: getattr(machine, key) for key in ("max_parallel", "max_children", "max_transitions", "failure_policy")
           if key in machine.declared_run}
    if machine.budget_seconds:
        run["budget_ms"] = machine.budget_seconds * 1000
    result = {"run": run}
    if params:
        result["params"] = params
    result["states"] = [_compile_state(machine, sid, state) for sid, state in machine.states.items()]
    result["transitions"] = list(_transitions(machine))
    return result


def compile_template(machine: Machine) -> dict:
    """Build a preview from the checked snapshot, without binding even default params."""
    return _assemble(machine, None)


def compile_machine(machine: Machine, given: dict | None = None) -> dict:
    return _assemble(machine, machine.bind(given))
