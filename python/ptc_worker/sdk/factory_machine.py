"""Load and validate local Prime format-1 machines without executing project code."""

from __future__ import annotations

import ast
import json
import keyword
import re
import stat
import tomllib
from dataclasses import dataclass, field
from graphlib import CycleError, TopologicalSorter
from hashlib import sha256
from pathlib import Path


class MachineError(ValueError):
    """A machine cannot be run as declared."""


STATE_ID = re.compile(r"[a-z0-9][a-z0-9-]{0,63}")
IDENTIFIER = re.compile(r"[a-z_][a-z0-9_]*")
PLACEHOLDER = re.compile(r"\{\{\s*([a-z_][a-z0-9_]*)\s*\}\}")
# A following brace may close a JSON object, e.g. {"result":{item}}.
SINGLE_BRACES = re.compile(r"(?<!\{)\{([a-z_][a-z0-9_]*)\}")
WORD = re.compile(r"[a-z0-9][a-z0-9_-]*")
TYPES = ("text", "int", "float", "bool", "json", "file")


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


def enum_values(kind):
    return [item.strip() for item in kind[5:-1].split(",")]


def port_type(value, at, records=None):
    value = text(value, at).strip()
    if value.startswith("list[") and value.endswith("]"):
        if value[5:-1].rstrip().endswith("?"):
            raise MachineError(f"{at}: list items cannot be optional")
        return f"list[{port_type(value[5:-1], at, records)}]"
    if value.startswith("enum(") and value.endswith(")"):
        values = enum_values(value)
        if len(values) != len(set(values)) or not all(WORD.fullmatch(word) for word in values):
            raise MachineError(f"{at}: expected distinct lowercase enum values")
        return f"enum({', '.join(values)})"
    if value not in TYPES and not (records and value in records):
        raise MachineError(f"{at}: unsupported type {value!r}; use a primitive, enum(...), list[T] or a record")
    return value


def record_types(raw):
    records = table(raw, "types")
    references = {}
    for name, fields in records.items():
        at = f"types.{name}"
        if not WORD.fullmatch(name) or name in (*TYPES, "enum", "list"):
            raise MachineError(f"{at}: invalid record name")
        if not table(fields, at):
            raise MachineError(f"{at}: expected at least one field")
        references[name] = set()
        for key, spec in fields.items():
            identifier(key, f"{at}.{key}")
            spec = text(spec, f"{at}.{key}").strip()
            kind = port_type(spec.removesuffix("?"), f"{at}.{key}", records)
            fields[key] = kind + ("?" if spec.endswith("?") else "")
            while kind.startswith("list["):
                kind = kind[5:-1].strip()
            if kind in records:
                references[name].add(kind)
    try:
        TopologicalSorter(references).prepare()
    except CycleError as exc:
        raise MachineError(f"types: recursive records: {' -> '.join(exc.args[1])}") from exc
    return records


def file_field(kind, records, path):
    """Find a file inside an output, including optional record fields."""
    kind = kind.removesuffix("?")
    if kind == "file":
        return path
    if kind.startswith("list["):
        return file_field(kind[5:-1], records, path + "[]")
    for name, field_type in records.get(kind, {}).items():
        if found := file_field(field_type, records, f"{path}.{name}"):
            return found


def check_value(value, kind, at, records=None):
    if kind == "file":
        if not isinstance(value, str) or not value.strip():
            raise MachineError(f"{at}: expected a nonempty file path")
        return
    if records and kind in records:
        fields = records[kind]
        if not isinstance(value, dict):
            raise MachineError(f"{at}: expected a {kind} object")
        for key in value:
            if key not in fields:
                raise MachineError(f"{at}.{key}: unknown field of {kind}")
        for key, spec in fields.items():
            if key in value:
                if value[key] is None:
                    raise MachineError(f"{at}.{key}: null is not a value; leave an optional field out")
                check_value(value[key], spec.removesuffix("?"), f"{at}.{key}", records)
            elif not spec.endswith("?"):
                raise MachineError(f"{at}.{key}: required field missing")
        return
    if kind.startswith("enum("):
        if value not in enum_values(kind):
            raise MachineError(f"{at}: expected {kind}, got {value!r}")
        return
    if kind.startswith("list["):
        if not isinstance(value, list):
            raise MachineError(f"{at}: expected {kind}, got {type(value).__name__}")
        for index, item in enumerate(value):
            check_value(item, kind[5:-1].strip(), f"{at}[{index}]", records)
        return
    matches = {"text": type(value) is str, "int": type(value) is int,
               "float": type(value) in (int, float), "bool": type(value) is bool, "json": True}
    if not matches.get(kind):
        raise MachineError(f"{at}: expected {kind}, got {type(value).__name__}")
    try:
        encoded = json.dumps(value, allow_nan=False)
        if json.loads(encoded) != value:
            raise ValueError("use JSON arrays and string object keys")
    except (TypeError, ValueError) as exc:
        raise MachineError(f"{at}: expected a JSON value: {exc}") from exc


def duration(value, at="run.budget"):
    if isinstance(value, str):
        match = re.fullmatch(r"(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?", value.strip(), re.ASCII)
        if match:
            seconds = sum(int(n or 0) * unit for n, unit in zip(match.groups(), (86400, 3600, 60, 1)))
            if 0 < seconds <= (2**64 - 1) // 1000:
                return seconds
    raise MachineError(f"{at}: expected a positive duration such as 90s or 1h30m")


def policy(value, at):
    if value not in ("fail_fast", "escalate", "continue"):
        raise MachineError(f"{at}: expected fail_fast, escalate or continue")
    return value


def read_file(root, relative, at, optional=False):
    path = Path(relative)
    if path.is_absolute() or ".." in path.parts or not (root / path).resolve().is_relative_to(root):
        raise MachineError(f"{at}: {relative!r} must stay inside the machine directory")
    try:
        if not stat.S_ISREG((root / path).stat().st_mode):
            raise MachineError(f"{at}: {relative!r} must be a regular file")
        return text((root / path).read_bytes().decode("utf-8"), relative)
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


@dataclass(frozen=True)
class Foreach:
    over: str
    max: int


@dataclass
class State:
    label: str
    prompt: str
    entry: bool
    next: list[str]
    join: list[str]
    inputs: dict[str, str]
    outputs: dict[str, str]
    foreach: Foreach | None = None
    kind: str = "agent"
    run: str | None = None
    route: dict[str, str] | None = None
    max_entries: int = 1
    retries: int = 0
    budget_seconds: int | None = None
    failure_policy: str | None = None
    python_digest: str | None = None
    model: str | None = None
    thinking: str | None = None
    resident: bool = False
    declared: frozenset[str] = field(default_factory=frozenset, kw_only=True)
    extra_joins: list[list[str]] = field(default_factory=list, kw_only=True)

    @property
    def join_groups(self):
        return [self.join, *self.extra_joins] if self.join else []

    def child_label(self, index: int, attempt: int = 1) -> str:
        suffix = f"-i{index}" if index else ""
        if attempt > 1:
            suffix += f"-a{attempt}"
        if len(self.label) + len(suffix) <= 64:
            return self.label + suffix
        # Keep long names with a common prefix distinct when adding the index.
        suffix = f"-{sha256(self.label.encode()).hexdigest()[:16]}{suffix}"
        return self.label[:64 - len(suffix)] + suffix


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
    description: str
    version: int
    author: str
    root: Path = Path(".")
    types: dict = field(default_factory=dict)
    failure_policy: str = "escalate"
    # Already validated templates for the run inspector. Keep these out of
    # the public graph, machine parameters and the execution fingerprint.
    templates: dict[str, dict[str, str]] = field(default_factory=dict, kw_only=True, repr=False, compare=False)
    declared_run: frozenset[str] = field(default_factory=frozenset, kw_only=True)

    @property
    def required_params(self) -> list[str]:
        return [name for name, spec in self.params.items() if "default" not in spec]

    def bind(self, given):
        given = table({} if given is None else given, "params")
        problems = []
        for name in given:
            if name not in self.params:
                declared = ", ".join(self.params) or "none"
                problems.append(f"params.{name}: unknown parameter (declared: {declared})")
        values = {}
        for name, spec in self.params.items():
            if name not in given and "default" not in spec:
                problems.append(f"params.{name}: required parameter missing ({name}={spec['type']})")
                continue
            value = given.get(name, spec.get("default"))
            try:
                check_value(value, spec["type"], f"params.{name}", self.types)
            except MachineError as exc:
                problems.append(str(exc))
            values[name] = value
        if problems:
            raise MachineError("\n".join(problems))
        return values


def check_python(root, target, at, templates=None):
    at = f"{at}.kind = python, {at}.run"
    file, _, function = text(target, at).rpartition(":")
    if not file.endswith(".py") or not IDENTIFIER.fullmatch(Path(file).stem) or not IDENTIFIER.fullmatch(function):
        raise MachineError(f"{at}: expected a relative file.py:function")
    source = read_file(root, file, at)
    try:
        module = ast.parse(source, filename=file)
    except SyntaxError as exc:
        raise MachineError(f"{at}: {exc}") from exc
    if not any(isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name == function
               for node in module.body):
        raise MachineError(f"{at}: no top-level def {function}(...) in {file}")
    if templates is not None:
        templates[file] = source
    return sha256(source.encode()).hexdigest()


def check_route(value, outputs, records, at):
    arms = table(value, at)
    on = text(arms.get("on"), f"{at}.on")
    port, dot, key = on.partition(".")
    kind = outputs.get(port)
    if dot:
        kind = records.get(kind, {}).get(key)
    if kind == "bool":
        expected = {"true", "false"}
    elif kind and kind.startswith("enum(") and kind.endswith(")"):
        expected = set(enum_values(kind))
    else:
        raise MachineError(f"{at}.on: {on!r} must name a required enum or bool output or record field")
    if arms.keys() - {"on"} != expected:
        raise MachineError(f"{at}: expected exactly the arms {sorted(expected)}")
    return arms


def load_roles(raw):
    roles = table(raw, "roles")
    for name, role in roles.items():
        at = f"roles.{name}"
        table(role, at, {"model", "thinking"})
        text(role.get("model"), f"{at}.model")
        if "thinking" in role:
            text(role["thinking"], f"{at}.thinking")
    return roles


def agent_settings(agent, roles, at):
    defaults = {}
    if "role" in agent:
        role = text(agent["role"], f"{at}.role")
        if "model" in agent:
            raise MachineError(f"{at}: role and model are mutually exclusive")
        if role not in roles:
            known = ", ".join(sorted(roles)) or "none"
            raise MachineError(f"{at}.role: unknown role {role!r} (declared: {known})")
        defaults = roles[role]
    for key in ("model", "thinking"):
        if key in agent:
            text(agent[key], f"{at}.{key}")
    return agent.get("model", defaults.get("model")), agent.get("thinking", defaults.get("thinking"))


def load_rubric(root, path, at, templates):
    source = read_file(root, path, at)
    try:
        rules = table(tomllib.loads(source), path, {"rule"}).get("rule")
    except tomllib.TOMLDecodeError as exc:
        raise MachineError(f"{path}: {exc}") from exc
    if not isinstance(rules, list) or not rules:
        raise MachineError(f"{path}: a rubric needs at least one [[rule]]")
    templates[path] = source
    lines = ["## Rubric", "", "Judge against these rules. Each finding names the rule it falls under "
             "and carries that rule's severity unless the evidence argues for another.", ""]
    seen = set()
    for i, rule in enumerate(rules):
        key = f"{path}: rule[{i}]"
        table(rule, key, {"id", "check", "default"})
        name = text(rule.get("id"), f"{key}.id")
        if not all(WORD.fullmatch(word) for word in name.split(".")):
            raise MachineError(f"{key}.id: expected dotted lowercase words like tests.unpinned")
        if name in seen:
            raise MachineError(f"{key}.id: rule {name!r} appears twice")
        seen.add(name)
        check = text(rule.get("check"), f"{key}.check").strip()
        severity = rule.get("default")
        if severity not in ("blocker", "major", "minor", "nit"):
            raise MachineError(f"{key}.default: expected blocker, major, minor or nit")
        lines.append(f"- `{name}` ({severity}): {check}")
    return "\n".join(lines)


def check_placeholders(prompt, inputs, params, at):
    for name in SINGLE_BRACES.findall(prompt):
        if name in inputs or name in params:
            raise MachineError(f"{at}: write {{{{{name}}}}} with double braces")
    for name in PLACEHOLDER.findall(prompt):
        if name not in inputs and name not in params:
            raise MachineError(f"{at}: unknown placeholder {name!r}")


def load_state(root, sid, raw, context, params, records, roles, templates):
    at = f"states.{sid}"
    if not STATE_ID.fullmatch(sid):
        raise MachineError(f"{at}: invalid state id")
    table(raw, at, {"entry", "agent", "next", "join", "inputs", "outputs", "foreach",
                    "kind", "run", "route", "max_entries", "retries", "budget", "failure_policy", "resident"})
    entry = raw.get("entry", False)
    if type(entry) is not bool:
        raise MachineError(f"{at}.entry: expected a boolean")
    kind = raw.get("kind", "agent")
    resident = raw.get("resident", False)
    if type(resident) is not bool:
        raise MachineError(f"{at}.resident: expected a boolean")
    if resident and (kind == "python" or raw.get("outputs") or raw.get("next") or
                     any(k in raw for k in ("route", "retries", "foreach"))):
        raise MachineError(f"{at}.resident: expected a terminal agent without outputs, next, route, retries or foreach")
    python_digest = None
    model = thinking = None
    declared = frozenset(raw)
    if kind == "python":
        if "agent" in raw or "foreach" in raw:
            raise MachineError(f"{at}.kind: python states cannot declare agent or foreach")
        python_digest = check_python(root, raw.get("run"), at, templates)
        prompt, label = "", sid
    elif kind == "agent" and "run" not in raw:
        agent = table(raw.get("agent"), f"{at}.agent", {"prompt", "name", "role", "model", "thinking", "rubric"})
        model, thinking = agent_settings(agent, roles, f"{at}.agent")
        if "name" in agent:
            declared |= {"agent.name"}
        path = text(agent.get("prompt"), f"{at}.agent.prompt")
        if not path.endswith(".md"):
            raise MachineError(f"{at}.agent.prompt: expected a Markdown file")
        prompt = read_file(root, path, f"{at}.agent.prompt")
        if context:
            templates["prompts/_context.md"] = context
        templates[path] = prompt
        prompt = (context.rstrip() + "\n\n" if context else "") + prompt.rstrip()
        label = text(agent.get("name", sid), f"{at}.agent.name")
        if len(label) > 64:
            raise MachineError(f"{at}.agent.name: maximum length is 64")
    else:
        raise MachineError(f"{at}.kind: use an agent or kind = 'python' with run")
    inputs = table(raw.get("inputs", {}), f"{at}.inputs")
    for name, source in inputs.items():
        key = f"{at}.inputs.{name}"
        identifier(name, key)
        if name in params:
            raise MachineError(f"{key}: also declared as a parameter")
        if not isinstance(source, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]*\.[a-z_][a-z0-9_]*\??", source):
            raise MachineError(f"{key}: expected state.port or state.port?")
    if kind == "agent":
        check_placeholders(prompt, inputs, params, f"{at}.agent.prompt ({path} or shared context)")
        if "rubric" in agent:
            rubric_path = text(agent["rubric"], f"{at}.agent.rubric")
            rubric = load_rubric(root, rubric_path, f"{at}.agent.rubric", templates)
            check_placeholders(rubric, inputs, params, f"{rubric_path}: {at}.agent.rubric")
            prompt += "\n\n" + rubric
    outputs = table(raw.get("outputs", {}), f"{at}.outputs")
    for name, output_type in outputs.items():
        identifier(name, f"{at}.outputs.{name}")
        if keyword.iskeyword(name):
            raise MachineError(f"{at}.outputs.{name}: Python keyword")
        key = f"{at}.outputs.{name}"
        if isinstance(output_type, str) and output_type.rstrip().endswith("?"):
            raise MachineError(f"{key}: optional outputs are not supported; emit every declared output")
        outputs[name] = port_type(output_type, key, records)
        if outputs[name] == "file":
            if kind == "python":
                raise MachineError(f"{key}: a python state cannot return a file output")
        elif nested := file_field(outputs[name], records, name):
            raise MachineError(f"{key}: file ports inside a list or a record are unsupported ({nested})")
    targets = raw.get("next", [])
    targets = state_ids([targets] if isinstance(targets, str) else targets, f"{at}.next")
    join = state_ids(raw.get("join", []), f"{at}.join")
    if "join" in raw and len(join) < 2:
        raise MachineError(f"{at}.join: expected at least two members")
    foreach = None
    if "foreach" in raw:
        spec = table(raw["foreach"], f"{at}.foreach", {"over", "max"})
        over = text(spec.get("over"), f"{at}.foreach.over")
        if over not in inputs:
            raise MachineError(f"{at}.foreach.over: {over!r} must name an input of this state")
        foreach = Foreach(over, integer(spec.get("max"), f"{at}.foreach.max", 256))
    route = None
    if "route" in raw:
        if targets or foreach:
            raise MachineError(f"{at}.route: cannot combine with next or aggregated foreach outputs")
        route = check_route(raw["route"], outputs, records, f"{at}.route")
    retries = raw.get("retries", 0)
    if type(retries) is not int or not 0 <= retries <= 10:
        raise MachineError(f"{at}.retries: expected 0..10")
    return State(label, prompt, entry, targets, join, inputs, outputs, foreach,
                 model=model, thinking=thinking, resident=resident, declared=declared,
                 kind=kind, run=raw.get("run"), route=route, retries=retries, python_digest=python_digest,
                 max_entries=integer(raw.get("max_entries", 1), f"{at}.max_entries", 1_000_000),
                 budget_seconds=duration(raw["budget"], f"{at}.budget") if "budget" in raw else None,
                 failure_policy=policy(raw["failure_policy"], f"{at}.failure_policy") if "failure_policy" in raw else None)


def reachable(edges, start):
    seen, todo = set(), list(start)
    while todo:
        key = todo.pop()
        if key not in seen:
            seen.add(key)
            todo.extend(edges[key])
    return seen


def dependencies(states):
    parents = {sid: set() for sid in states}
    edges = {sid: set() for sid in states}
    for sid, state in states.items():
        arms = {key: dst for key, dst in (state.route or {}).items() if key != "on"}
        for target in [*state.next, *arms.values()]:
            at = f"states.{sid}." + ("route" if arms else "next")
            if not isinstance(target, str) or target not in states:
                raise MachineError(f"{at}: unknown target {target!r}")
            if arms and states[target].join:
                raise MachineError(f"{at}: join {target} must be reached with next")
            parents[target].add(sid)
            edges[sid].add(target)
    entries = [sid for sid, state in states.items() if state.entry]
    if not entries:
        raise MachineError("states: declare at least one entry = true")
    missing = states.keys() - reachable(edges, entries)
    if missing:
        raise MachineError(f"states: unreachable {sorted(missing)}; check entry, edges and cycles")
    # A classic static fan-in uses one explicit join. In a routed graph,
    # mutually exclusive branches may instead lead to the same state.
    static = not any(s.route or s.max_entries > 1 for s in states.values())
    for sid, state in states.items():
        if (state.join or (static and len(parents[sid]) > 1)) and set(state.join) != parents[sid]:
            raise MachineError(f"states.{sid}.join: must match incoming next edges {sorted(parents[sid])}")
        for name, source in state.inputs.items():
            producer, port = source.removesuffix("?").split(".")
            if producer not in states or port not in states[producer].outputs:
                raise MachineError(f"states.{sid}.inputs.{name}: {source} must name an output of a predecessor")
            if not source.endswith("?"):
                if producer == sid or state.entry:
                    raise MachineError(f"states.{sid}.inputs.{name}: self and entry inputs must be optional (add ?)")
                if producer not in reachable(parents, parents[sid]) and not states[producer].entry:
                    raise MachineError(f"states.{sid}.inputs.{name}: {source} must name a predecessor")
            if state.foreach and state.foreach.over == name:
                kind = states[producer].outputs[port]
                if kind != "json" and not kind.startswith("list["):
                    raise MachineError(f"states.{sid}.foreach.over: {source} must declare json or list[T]")
    return parents


def load_machine(path: str | Path) -> Machine:
    location = Path(path)
    root = (location.parent if location.name == "machine.toml" and not location.is_dir() else location).resolve()
    try:
        raw = tomllib.loads(read_file(root, "machine.toml", "machine.toml"))
        table(raw, "machine", {"format", "name", "version", "description", "author", "params", "run", "states", "types", "roles"})
        if type(raw.get("format")) is not int or raw["format"] != 1:
            raise MachineError("format: expected format = 1")
        name = text(raw.get("name"), "name")
        if not STATE_ID.fullmatch(name):
            raise MachineError("name: expected a lowercase machine name of up to 64 characters")
        version = integer(raw.get("version"), "version")
        description = text(raw.get("description"), "description")
        if "author" in raw and not isinstance(raw["author"], str):
            raise MachineError("author: expected text")
        records = record_types(raw.get("types", {}))
        roles = load_roles(raw.get("roles", {}))
        params = table(raw.get("params", {}), "params")
        for key, spec in params.items():
            at = f"params.{key}"
            identifier(key, at)
            table(spec, at, {"type", "default", "description"})
            kind = port_type(spec.get("type"), f"{at}.type", records)
            spec["type"] = kind
            if "default" in spec:
                check_value(spec["default"], kind, f"{at}.default", records)
            if "description" in spec and not isinstance(spec["description"], str):
                raise MachineError(f"{at}.description: expected text")
        run = table(raw.get("run", {}), "run", {"max_parallel", "max_children", "max_transitions", "budget", "failure_policy"})
        budget = duration(run["budget"]) if "budget" in run else None
        context = read_file(root, "prompts/_context.md", "shared context", optional=True)
        entries = table(raw.get("states"), "states")
        if not 1 <= len(entries) <= 1024:
            raise MachineError("states: expected 1..1024 states")
        templates = {sid: {} for sid in entries}
        states = {sid: load_state(root, sid, data, context, params, records, roles, templates[sid])
                  for sid, data in entries.items()}
        labels = set()
        for sid, state in states.items():
            if budget and state.budget_seconds and state.budget_seconds > budget:
                raise MachineError(f"states.{sid}.budget: exceeds the run budget")
            if state.kind == "python":
                continue
            for index in range(state.foreach.max if state.foreach else 1):
                label = state.child_label(index)
                if label in labels:
                    raise MachineError(f"states.{sid}: child labels must be unique, duplicate {label!r}")
                labels.add(label)
        return Machine(name, params, states, dependencies(states),
                       integer(run.get("max_parallel", 8), "run.max_parallel", 64),
                       integer(run.get("max_children", 10000), "run.max_children", 1000000),
                       integer(run.get("max_transitions", min(10000, len(states) * 10)), "run.max_transitions", 10000),
                       budget, description, version, raw.get("author", ""), root, records,
                       policy(run.get("failure_policy", "escalate"), "run.failure_policy"),
                       templates=templates, declared_run=frozenset(run))
    except (MachineError, tomllib.TOMLDecodeError) as exc:
        raise MachineError(f"{root}/machine.toml: {exc}") from exc
