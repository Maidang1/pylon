"""Local, single-entry-per-state subset of Prime's format-1 machine directory."""

from __future__ import annotations

import json
import keyword
import re
import tomllib
from dataclasses import dataclass
from graphlib import CycleError, TopologicalSorter
from pathlib import Path


class MachineError(ValueError):
    """A machine cannot be run as declared."""


STATE_ID = re.compile(r"[a-z0-9][a-z0-9-]{0,63}")
IDENTIFIER = re.compile(r"[a-z_][a-z0-9_]*")
PLACEHOLDER = re.compile(r"\{\{\s*([a-z_][a-z0-9_]*)\s*\}\}")
SINGLE_BRACES = re.compile(r"(?<!\{)\{([a-z_][a-z0-9_]*)\}(?!\})")
TYPES = ("text", "int", "float", "bool", "json")


def table(value, at, allowed=None):
    if not isinstance(value, dict):
        raise MachineError(f"{at}: expected a table")
    if allowed is not None:
        for key in value:
            if key not in allowed:
                raise MachineError(f"{at}.{key}: unsupported field in local machines")
    return value


def text(value, at):
    if not isinstance(value, str) or not value.strip():
        raise MachineError(f"{at}: expected nonempty text")
    return value


def integer(value, at, maximum=None):
    if type(value) is not int or value < 1 or (maximum is not None and value > maximum):
        bounds = f"1..{maximum}" if maximum is not None else "a positive integer"
        raise MachineError(f"{at}: expected {bounds}")
    return value


def identifier(value, at):
    if not IDENTIFIER.fullmatch(value):
        raise MachineError(f"{at}: expected a lowercase identifier")


def port_type(value, at):
    if value not in TYPES:
        raise MachineError(f"{at}: unsupported type {value!r}; supported types: {', '.join(TYPES)}")
    return value


def check_value(value, kind, at):
    matches = {"text": type(value) is str, "int": type(value) is int,
               "float": type(value) in (int, float), "bool": type(value) is bool, "json": True}
    if not matches[kind]:
        raise MachineError(f"{at}: expected {kind}, got {type(value).__name__}")
    try:
        encoded = json.dumps(value, allow_nan=False)
        if json.loads(encoded) != value:
            raise ValueError("use JSON arrays and string object keys")
    except (TypeError, ValueError) as exc:
        raise MachineError(f"{at}: expected a JSON value: {exc}") from exc


def duration(value):
    if isinstance(value, str):
        match = re.fullmatch(r"(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", value.strip(), re.ASCII)
        if match:
            seconds = sum(int(n or 0) * unit for n, unit in zip(match.groups(), (86400, 3600, 60, 1)))
            if 0 < seconds <= (2**64 - 1) // 1000:
                return seconds
    raise MachineError("run.budget: expected a positive duration such as 90s or 1h30m")


def read_file(root, relative, at, optional=False):
    path = Path(relative)
    if path.is_absolute() or ".." in path.parts or not (root / path).resolve().is_relative_to(root):
        raise MachineError(f"{at}: {relative!r} must stay inside the machine directory")
    try:
        return text((root / path).read_text(encoding="utf-8"), relative).strip()
    except FileNotFoundError as exc:
        if optional:
            return ""
        raise MachineError(f"{at}: cannot read {relative}: {exc.strerror}") from exc
    except (OSError, UnicodeError) as exc:
        raise MachineError(f"{at}: cannot read {relative}: {exc}") from exc


def state_ids(value, at):
    if not isinstance(value, list) or not all(isinstance(v, str) and STATE_ID.fullmatch(v) for v in value):
        raise MachineError(f"{at}: expected a list of state ids")
    if len(set(value)) != len(value):
        raise MachineError(f"{at}: duplicate state id")
    return value


@dataclass
class State:
    label: str
    prompt: str
    entry: bool
    next: list[str]
    join: list[str]
    inputs: dict[str, str]
    outputs: dict[str, str]


@dataclass
class Machine:
    name: str
    params: dict
    states: dict[str, State]
    predecessors: dict[str, set[str]]
    max_parallel: int
    max_children: int
    max_transitions: int
    budget_seconds: int | None

    def bind(self, given):
        given = table({} if given is None else given, "params")
        for name in given:
            if name not in self.params:
                raise MachineError(f"params.{name}: unknown parameter")
        values = {}
        for name, spec in self.params.items():
            if name not in given and "default" not in spec:
                raise MachineError(f"params.{name}: required parameter missing")
            value = given.get(name, spec.get("default"))
            check_value(value, spec["type"], f"params.{name}")
            values[name] = value
        return values


def load_state(root, sid, raw, context, params):
    at = f"states.{sid}"
    if not STATE_ID.fullmatch(sid):
        raise MachineError(f"{at}: invalid state id")
    table(raw, at, {"entry", "agent", "next", "join", "inputs", "outputs"})
    entry = raw.get("entry", False)
    if type(entry) is not bool:
        raise MachineError(f"{at}.entry: expected a boolean")
    agent = table(raw.get("agent"), f"{at}.agent", {"prompt", "name"})
    path = text(agent.get("prompt"), f"{at}.agent.prompt")
    if not path.endswith(".md"):
        raise MachineError(f"{at}.agent.prompt: expected a Markdown file")
    prompt = read_file(root, path, f"{at}.agent.prompt")
    if context:
        prompt = context + "\n\n" + prompt
    label = text(agent.get("name", sid), f"{at}.agent.name")
    if len(label) > 64:
        raise MachineError(f"{at}.agent.name: maximum length is 64")
    inputs = table(raw.get("inputs", {}), f"{at}.inputs")
    for name, source in inputs.items():
        key = f"{at}.inputs.{name}"
        identifier(name, key)
        if name in params:
            raise MachineError(f"{key}: also declared as a parameter")
        if not isinstance(source, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]*\.[a-z_][a-z0-9_]*", source):
            raise MachineError(f"{key}: expected a required state.port reference")
    for name in SINGLE_BRACES.findall(prompt):
        if name in inputs or name in params:
            raise MachineError(f"{at}.agent.prompt ({path} or shared context): write {{{{{name}}}}} with double braces")
    for name in PLACEHOLDER.findall(prompt):
        if name not in inputs and name not in params:
            raise MachineError(f"{at}.agent.prompt ({path} or shared context): unknown placeholder {name!r}")
    outputs = table(raw.get("outputs", {}), f"{at}.outputs")
    for name, kind in outputs.items():
        identifier(name, f"{at}.outputs.{name}")
        if keyword.iskeyword(name):
            raise MachineError(f"{at}.outputs.{name}: Python keyword")
        port_type(kind, f"{at}.outputs.{name}")
    targets = raw.get("next", [])
    targets = state_ids([targets] if isinstance(targets, str) else targets, f"{at}.next")
    join = state_ids(raw.get("join", []), f"{at}.join")
    if "join" in raw and len(join) < 2:
        raise MachineError(f"{at}.join: expected at least two members")
    return State(label, prompt, entry, targets, join, inputs, outputs)


def dependencies(states):
    predecessors = {sid: set() for sid in states}
    for sid, state in states.items():
        for successor in state.next:
            if successor not in states:
                raise MachineError(f"states.{sid}.next: unknown target {successor!r}")
            predecessors[successor].add(sid)
    try:
        order = list(TopologicalSorter(predecessors).static_order())
    except CycleError as exc:
        raise MachineError(f"states: cycles are unsupported: {' -> '.join(exc.args[1])}") from exc
    ancestors = {}
    for sid in order:
        state, parents = states[sid], predecessors[sid]
        if parents and state.entry:
            raise MachineError(f"states.{sid}.entry: an entry with incoming edges is unsupported")
        if not parents and not state.entry:
            raise MachineError(f"states.{sid}: unreachable; declare entry = true or an incoming next")
        if (len(parents) > 1 or state.join) and set(state.join) != parents:
            raise MachineError(f"states.{sid}.join: must match incoming next edges {sorted(parents)}")
        ancestors[sid] = parents.union(*(ancestors[parent] for parent in parents))
        for name, source in state.inputs.items():
            producer, port = source.split(".")
            if producer not in ancestors[sid] or port not in states[producer].outputs:
                raise MachineError(f"states.{sid}.inputs.{name}: {source} must name an output of a predecessor")
    return predecessors


def load_machine(path: str | Path) -> Machine:
    location = Path(path)
    root = (location.parent if location.name == "machine.toml" and not location.is_dir() else location).resolve()
    try:
        raw = tomllib.loads(read_file(root, "machine.toml", "machine.toml"))
        table(raw, "machine", {"format", "name", "version", "description", "author", "params", "run", "states"})
        if type(raw.get("format")) is not int or raw["format"] != 1:
            raise MachineError("format: expected format = 1")
        name = text(raw.get("name"), "name")
        if not STATE_ID.fullmatch(name):
            raise MachineError("name: expected a lowercase machine name of up to 64 characters")
        integer(raw.get("version"), "version")
        text(raw.get("description"), "description")
        if "author" in raw and not isinstance(raw["author"], str):
            raise MachineError("author: expected text")
        params = table(raw.get("params", {}), "params")
        for key, spec in params.items():
            at = f"params.{key}"
            identifier(key, at)
            table(spec, at, {"type", "default", "description"})
            kind = port_type(spec.get("type"), f"{at}.type")
            if "default" in spec:
                check_value(spec["default"], kind, f"{at}.default")
            if "description" in spec and not isinstance(spec["description"], str):
                raise MachineError(f"{at}.description: expected text")
        run = table(raw.get("run", {}), "run", {"max_parallel", "max_children", "max_transitions", "budget"})
        context = read_file(root, "prompts/_context.md", "shared context", optional=True)
        entries = table(raw.get("states"), "states")
        if not 1 <= len(entries) <= 1024:
            raise MachineError("states: expected 1..1024 states")
        states = {sid: load_state(root, sid, data, context, params) for sid, data in entries.items()}
        labels = [state.label for state in states.values()]
        if len(set(labels)) != len(labels):
            raise MachineError("states: child labels must be unique")
        return Machine(name, params, states, dependencies(states),
                       integer(run.get("max_parallel", 8), "run.max_parallel", 64),
                       integer(run.get("max_children", 10000), "run.max_children", 1000000),
                       integer(run.get("max_transitions", min(10000, len(states) * 10)), "run.max_transitions", 10000),
                       duration(run["budget"]) if "budget" in run else None)
    except (MachineError, tomllib.TOMLDecodeError) as exc:
        raise MachineError(f"{root}/machine.toml: {exc}") from exc
