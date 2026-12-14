"""Turn a checked v1 inline-agent machine into a reloadable format-1 directory."""

from __future__ import annotations

import json
import shutil
from pathlib import Path
from tempfile import TemporaryDirectory

from .factory_compile import _contract, instructions
from .factory_machine import MachineError, SINGLE_BRACES, identifier, load_machine
from .factory_markdown import MachineMd
from .factory_spec import emit_schema, machine_form


def _duration(ms):
    seconds = ms // 1000
    words = ""
    for unit, scale in (("d", 86400), ("h", 3600), ("m", 60), ("s", 1)):
        count, seconds = divmod(seconds, scale)
        if count:
            words += f"{count}{unit}"
    return words


def _toml(value):
    if isinstance(value, dict):
        return "{ " + ", ".join(f"{key} = {_toml(item)}" for key, item in value.items()) + " }"
    return json.dumps(value, ensure_ascii=False).replace("\x7f", "\\u007f")


def _check_conversion(spec):
    """Collect independent losses before generating any file or choosing a destination."""
    if spec["params"]:
        yield "params have no converted form; declare each under [params] and use {{name}} in prompts"
    if spec["run"].get("budget_ms", 0) % 1000:
        yield f"run.budget_ms {spec['run']['budget_ms']} is not a whole number of seconds"
    for state in spec["states"]:
        at = f"state {state['id']}"
        if state.get("budget_ms", 0) % 1000:
            yield f"{at}.budget_ms {state['budget_ms']} is not a whole number of seconds"
        if "python" in state:
            call = state["python"]
            module, function = call["import"], call["callable"]
            yield (f'{at} imports {module}.{function}; copy the module into the machine directory '
                   f'and declare kind = "python", run = "nodes/{module}.py:{function}"')
        elif isinstance(agent := state["subagent"], str):
            yield f"{at} runs the harness subagent {agent!r}; inline its prompt first"
        else:
            for key in agent:
                if key not in ("prompt", "model", "thinking", "name"):
                    yield f"{at}: the subagent key {key!r} has no machine.toml form"


def _edges(spec, problems):
    targets = {state["id"]: [] for state in spec["states"]}
    joins = {}
    plain = set()
    for edge in spec["transitions"]:
        src, dst = edge["from"], edge["to"]
        if edge.get("when") is not None:
            guard = json.dumps(edge["when"], ensure_ascii=False, separators=(",", ":"))
            problems.append(f'the guarded transition "{src}" -> {dst} (when {guard}) has no machine.toml form: '
                            "switch on an enum output with route, or compute the choice in a python state")
            continue
        if isinstance(src, list):
            if len(src) < 2:
                problems.append(f"a join ending at state {dst!r} needs at least two members")
                continue
            if dst in joins:
                problems.append(f"more than one join ends at state {dst!r}")
                continue
            joins[dst] = src
            for member in src:
                targets[member].append(dst)
        else:
            plain.add(dst)
            targets[src].append(dst)
    for dst in joins:
        if dst in plain:
            problems.append(f"state {dst!r} is reached by both a join and a plain transition")
    return targets, joins


def _convert_state(state, run, files, records):
    sid = state["id"]
    at = f"state {sid}"
    agent = state["subagent"]
    result = {}
    if state.get("entry"):
        result["entry"] = True
    path = f"prompts/{sid}.md"
    result["agent"] = {"prompt": path, **{k: agent[k] for k in ("model", "thinking", "name") if agent.get(k)}}
    inputs, outputs = {}, {}
    for port in state.get("inputs") or []:
        identifier(port["name"], f"{at} input")
        inputs[port["name"]] = port["from"] + ("?" if port.get("optional") else "")
    prompt = agent["prompt"].rstrip()
    if "emit" in state:
        outputs, schema = emit_schema(state)
        for name, fields in schema.items():
            if name in records and list(records[name].items()) != list(fields.items()):
                raise MachineError(f"{at} emit: conflicting record {name!r} cannot share one [types.{name}]")
            records[name] = fields
        contract = _contract(outputs, schema)
        prompt = prompt.removesuffix(instructions(outputs, inputs, contract["records"]))
    else:
        for port in state.get("outputs") or []:
            identifier(port["name"], f"{at} output")
            outputs[port["name"]] = port["type"]
    if inputs:
        result["inputs"] = inputs
    if outputs:
        result["outputs"] = outputs
    files[path] = SINGLE_BRACES.sub(
        lambda m: "{" + m[0] + "}" if m[1] in inputs else m[0], prompt
    ).rstrip() + "\n"
    if state.get("max_entries", 1) != 1:
        result["max_entries"] = state["max_entries"]
    if state.get("retries"):
        result["retries"] = state["retries"]
    if "budget_ms" in state:
        result["budget"] = _duration(state["budget_ms"])
    if "failure_policy" in state and state["failure_policy"] != run.get("failure_policy"):
        result["failure_policy"] = state["failure_policy"]
    if state.get("foreach") is not None:
        result["foreach"] = {k: state["foreach"][k] for k in ("over", "max")}
    if state.get("lifecycle") == "resident":
        result["resident"] = True
    return result


def directory_files(md: MachineMd) -> dict[str, str]:
    spec = machine_form(md.spec)
    problems = list(_check_conversion(spec))
    targets, joins = _edges(spec, problems)
    if problems:
        raise MachineError("\n".join(f"{md.name}: {problem}" for problem in problems))
    version = int(md.version) if md.version.isascii() and md.version.isdigit() and len(md.version) <= 20 else 1
    header = {"format": 1, "name": md.name, "version": version if 1 <= version < 2**64 else 1,
              "description": md.description}
    if md.author:
        header["author"] = md.author
    lines = [f"{key} = {_toml(value)}" for key, value in header.items()]

    def section(name, fields):
        lines.extend(("", f"[{name}]"))
        lines.extend(f"{key} = {_toml(value)}" for key, value in fields.items())

    run = {}
    if "budget_ms" in spec["run"]:
        run["budget"] = _duration(spec["run"]["budget_ms"])
    for key in ("max_parallel", "max_children", "max_transitions", "failure_policy"):
        if key in spec["run"]:
            run[key] = spec["run"][key]
    if run:
        section("run", run)
    prompts, records = {}, {}
    for state in spec["states"]:
        sid = state["id"]
        fields = _convert_state(state, run, prompts, records)
        if sid in joins:
            fields["join"] = joins[sid]
        if targets[sid]:
            fields["next"] = targets[sid][0] if len(targets[sid]) == 1 else targets[sid]
        section(f"states.{sid}", fields)
    for name, fields in records.items():
        section(f"types.{name}", fields)
    return {"machine.toml": "\n".join(lines) + "\n", **prompts}


def convert(md: MachineMd, out: Path):
    """Validate in isolation first. copytree requires a new destination, even for an empty dir."""
    files = directory_files(md)
    if out.exists() or out.is_symlink():
        raise MachineError(f"{out} already exists; choose a new directory")
    with TemporaryDirectory(prefix="pylon-convert-") as tmp:
        root = Path(tmp)
        (root / "prompts").mkdir()
        for name, contents in files.items():
            (root / name).write_text(contents, encoding="utf-8")
        try:
            load_machine(root)
        except MachineError as exc:
            raise MachineError(f"cannot load {md.name}: {str(exc).replace(str(root.resolve()), md.name)}") from exc
        shutil.copytree(root, out)
    load_machine(out)
    return {"ok": True, "name": md.name, "path": str(out), "files": list(files)}
