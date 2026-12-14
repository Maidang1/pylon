"""Data-only discovery and offline operations for local and bundled machines."""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

from .factory_compile import compile_machine, compile_template, parse_bindings
from .factory_convert import convert
from .factory_legacy import load_markdown
from .factory_machine import Machine, MachineError, load_machine
from .factory_markdown import MachineMd, parse_machine_md
from .factory_seeds import SEEDS


@dataclass
class Entry:
    source: str
    path: str
    machine: Machine | MachineMd

    def summary(self):
        machine = self.machine
        return {
            "name": machine.name, "source": self.source, "path": self.path,
            "kind": "file" if isinstance(machine, MachineMd) else "directory",
            "description": machine.description, "version": str(machine.version), "author": machine.author,
            "required_params": machine.required_params,
        }


def _read_md(path):
    return parse_machine_md(path.read_bytes(), path)


def _markdown_templates(spec):
    """A v1 reference describes its work without opening the referenced module or role."""
    for state in spec.get("states") or spec["nodes"]:
        sid = state["id"]
        agent = state.get("subagent")
        if "python" in state:
            call = state["python"]
            body = f"Runs {call['import']}.{call['callable']} from the session's working directory."
        elif isinstance(agent, str):
            body = f"Runs the harness subagent entry '{agent}'; its content is the prompt."
        else:
            body = agent["prompt"]
        yield sid, {f"MACHINE.md · {sid}": body}


def _create(path, content):
    if path.is_dir():
        raise MachineError(f"{path} is a directory (pass a file path)")
    path.parent.mkdir(parents=True, exist_ok=True)
    try:
        with path.open("xb") as stream:
            stream.write(content)
    except FileExistsError as exc:
        raise MachineError(f"{path} already exists; refusing to overwrite it") from exc


class MachineLibrary:
    def __init__(self, workspace=None, home=None, *, harness=None):
        self._workspace = workspace
        self._home = home
        self.harness = harness

    @property
    def workspace(self) -> Path:
        return Path(self._workspace).absolute() if self._workspace else Path.cwd()

    @property
    def user_dir(self):
        return Path(self._home or os.environ.get("PYLON_HOME") or Path.home() / ".pylon").absolute() / "machines"

    def _path(self, target):
        return self.workspace / Path(target).expanduser()

    def _levels(self):
        project = self.workspace / ".pylon/machines"
        yield "project", project
        override = os.environ.get("PYLON_MACHINES_DIR", "").strip()
        yield "repo", self._path(override) if override else None
        if self.user_dir != project:
            yield "user", self.user_dir

    @staticmethod
    def _folders(root):
        if root is None:
            for name in sorted(SEEDS):
                yield name, "builtin:" + name, "seed"
            return
        try:
            folders = sorted(folder for folder in root.iterdir() if folder.is_dir())
        except FileNotFoundError:
            return
        # Each level processes all directories before any single-file claims.
        markdown = []
        for folder in folders:
            if (folder / "machine.toml").is_file():
                yield folder.name, str(folder), "directory"
            elif (folder / "MACHINE.md").is_file():
                markdown.append(folder)
        for folder in markdown:
            yield folder.name, str(folder / "MACHINE.md"), "file"

    def _scan(self):
        claims, warnings = {}, []
        for source, root in self._levels():
            for name, path, kind in self._folders(root):
                try:
                    if kind == "seed":
                        machine = parse_machine_md(SEEDS[name].encode(), path)
                    elif kind == "file":
                        machine = _read_md(Path(path))
                    else:
                        machine = load_machine(path)
                        if machine.name != name:
                            raise MachineError(f"{path}/machine.toml: declares the name {machine.name!r}, "
                                               f"expected directory name {name!r}")
                except (MachineError, OSError) as exc:
                    warnings.append(str(exc))
                    claims.setdefault(name, str(exc))
                else:
                    claims.setdefault(machine.name, Entry(source, path, machine))
        return claims, warnings

    def list(self) -> dict:
        """Broken folders keep their claim, including when a lower level has a usable copy."""
        claims, warnings = self._scan()
        machines = [entry.summary() for _, entry in sorted(claims.items()) if isinstance(entry, Entry)]
        return {"ok": True, "machines": machines, "warnings": warnings}

    def _resolve(self, target, *, name_only=False) -> Machine | MachineMd:
        name = str(target)
        if name.startswith("builtin:") and not name_only:
            seed = SEEDS.get(name.removeprefix("builtin:"))
            if seed is None:
                raise MachineError(f"unknown bundled machine {name!r}")
            return parse_machine_md(seed.encode(), name)
        path = self._path(target)
        explicit = isinstance(target, Path) or name.startswith((".", "~")) or "/" in name
        if not name_only and (explicit or name == "machine.toml" or name.lower().endswith(".md")):
            if path.is_file() and path.name != "machine.toml" or path.suffix.lower() == ".md" and not path.is_dir():
                return _read_md(path)
            if (path / "MACHINE.md").is_file() and not (path / "machine.toml").is_file():
                return _read_md(path / "MACHINE.md")
            return load_machine(path)
        claims, _ = self._scan()
        found = claims.get(name)
        if isinstance(found, str):
            raise MachineError(f"library machine {name!r} exists but is broken ({found})")
        if found:
            return found.machine
        if not name_only:
            # A bare working-directory machine is a fallback for existing callers.
            if (path / "machine.toml").is_file():
                return load_machine(path)
            if (path / "MACHINE.md").is_file():
                return _read_md(path / "MACHINE.md")
        raise MachineError(f"no library machine named {name!r}. Run 'pylon-agent factory list' to see available machines")

    def load(self, target: str | Path) -> Machine:
        machine = self._resolve(target)
        if isinstance(machine, MachineMd):
            return load_markdown(machine, self.workspace, self.harness)
        return machine

    def describe(self, name) -> dict:
        """Inspect a library machine before launch, including unbound params and state files."""
        machine = self._resolve(name, name_only=True)
        if isinstance(machine, MachineMd):
            spec, params = machine.spec, []
            templates = dict(_markdown_templates(spec))
        else:
            spec = compile_template(machine)
            params = [{"name": key, **declaration} for key, declaration in machine.params.items()]
            templates = machine.templates
        files = {path: body for sources in templates.values() for path, body in sources.items()}
        paths = files if isinstance(machine, MachineMd) else sorted(files)
        return {
            "name": machine.name, "version": machine.version, "description": machine.description,
            "author": machine.author, "spec": spec, "params": params,
            "files": [{"path": path, "text": files[path]} for path in paths],
            "state_files": [{"state": sid, "paths": list(sources)} for sid, sources in templates.items()],
        }

    def compile(self, target, *, bindings=(), params=None) -> dict:
        machine = self._resolve(target)
        if isinstance(machine, MachineMd):
            if bindings or params:
                raise MachineError(f"{machine.name} is a MACHINE.md machine, which takes no parameters")
            return machine.spec
        given = parse_bindings(machine, bindings, self.workspace) if bindings else params
        return compile_machine(machine, given)

    def import_machine(self, source) -> dict:
        path = self._path(source)
        if not path.is_file():
            raise MachineError(f"machine file not found: {path}")
        md = _read_md(path)
        folder = self.user_dir / md.name
        if (folder / "machine.toml").is_file():
            raise MachineError(f"{folder} is a machine directory; rename the machine or move the directory first")
        destination = folder / "MACHINE.md"
        _create(destination, md.content)
        return {"ok": True, "name": md.name, "path": str(destination), "created": True}

    def export_machine(self, name, out) -> dict:
        md = self._resolve(name, name_only=True)
        if not isinstance(md, MachineMd):
            raise MachineError(f"{name} is a machine directory; copy the directory instead")
        path = self._path(out)
        _create(path, md.content)
        return {"ok": True, "name": md.name, "path": str(path), "source": "library"}

    def convert(self, source, out) -> dict:
        path = self._path(source)
        md = _read_md(path) if path.is_file() else self._resolve(source)
        if not isinstance(md, MachineMd):
            raise MachineError(f"{source} is already a machine directory")
        return convert(md, self._path(out))
