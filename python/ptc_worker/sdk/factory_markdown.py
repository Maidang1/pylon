"""Prime v1 MACHINE.md files. Parse as data and retain the original bytes."""

from __future__ import annotations

import json
from dataclasses import dataclass

from .factory_machine import MachineError, STATE_ID
from .factory_spec import machine_form


@dataclass(frozen=True)
class MachineMd:
    name: str
    description: str
    version: str
    author: str
    spec: dict
    content: bytes

    @property
    def required_params(self):
        return []  # v1 specs already have their values bound


def _scalar(key, raw):
    value = raw.strip()
    if not value:
        raise MachineError(f"frontmatter field {key!r} requires a value")
    if len(value) >= 2 and value[0] == value[-1]:
        if value[0] == "'":
            return value[1:-1].replace("''", "'")
        if value[0] == '"':
            try:
                return json.loads(value)
            except ValueError as exc:
                raise MachineError(f"frontmatter {key} has an invalid double-quoted value ({exc})") from exc
    if ":" in value:
        raise MachineError(f"frontmatter {key}: quote the value to include ':' characters")
    return value


def _metadata(lines):
    if next(lines).rstrip() != "---":
        raise MachineError("MACHINE.md must start with a `---` frontmatter block")
    fields, errors = {}, []
    for number, line in enumerate(lines, 2):
        if line.rstrip() == "---":
            break
        key, colon, raw = line.partition(":")
        key = key.strip()
        if not colon:
            errors.append(f"frontmatter line {number} must be `key: value`")
        elif key not in ("name", "description", "version", "author"):
            errors.append(f"unknown frontmatter key {key!r}")
        elif key in fields:
            errors.append(f"frontmatter field {key!r} is declared more than once")
        else:
            try:
                fields[key] = _scalar(key, raw)
            except MachineError as exc:
                errors.append(str(exc))
    else:
        raise MachineError("frontmatter is not closed")
    name = fields.get("name", "")
    if not STATE_ID.fullmatch(name) or name.endswith("-"):
        errors.append("machine name must be 1..64 lowercase letters, digits or hyphens, without a leading or trailing hyphen")
    description = fields.get("description", "")
    if not description.strip() or len(description) > 1024 or "\n" in description or "\r" in description:
        errors.append("frontmatter description is required on one line (up to 1024 characters)")
    if errors:
        raise MachineError("; ".join(errors))
    return fields


def _spec_block(lines):
    blocks = []
    for line in lines:
        if not line.lstrip().startswith("```"):
            continue
        tag = line.strip()[3:].strip()
        body = []
        for line in lines:
            if line.rstrip() == "```":
                break
            body.append(line)
        else:
            raise MachineError(f"the ```{tag} fence is never closed")
        if tag == "machine-spec":
            blocks.append("\n".join(body))
    if len(blocks) != 1:
        raise MachineError(f"MACHINE.md requires exactly one fenced ```machine-spec block; found {len(blocks)}")
    try:
        spec = json.loads(blocks[0])
        json.dumps(spec, allow_nan=False)
    except ValueError as exc:
        raise MachineError(f"the ```machine-spec block must contain a JSON object ({exc})") from exc
    if not isinstance(spec, dict):
        raise MachineError("the ```machine-spec block must contain a JSON object")
    machine_form(spec)
    return spec


def parse_machine_md(content: bytes, source) -> MachineMd:
    try:
        raw = content.decode("utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
        lines = iter(raw.split("\n"))
        fields = _metadata(lines)
        return MachineMd(fields["name"], fields["description"], fields.get("version", ""),
                         fields.get("author", ""), _spec_block(lines), content)
    except (MachineError, UnicodeError) as exc:
        raise MachineError(f"{source}: {exc}") from exc
