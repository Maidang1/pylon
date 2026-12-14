"""Import the personal packages selected by the daemon, once per kernel."""

from __future__ import annotations

import importlib.util
import keyword
import sys
from pathlib import Path
from typing import Any


class UnavailableSkill:
    def __init__(self, name: str, error: str) -> None:
        self._message = f"Python skill {name} is unavailable: {error}"

    def __getattr__(self, name: str) -> Any:
        raise ImportError(self._message)

    def __call__(self, *args: Any, **kwargs: Any) -> Any:
        raise ImportError(self._message)


class SkillModules:
    def __init__(self) -> None:
        self._results: dict[str, dict[str, str]] = {}

    def load(self, packages: list[dict[str, str]], namespace: dict[str, Any],
             reserved: set[str]) -> list[dict[str, str]]:
        rows = []
        for package in packages:
            name, path = package["name"], package["path"]
            module = name.replace("-", "_")
            if path not in self._results:
                row = {"name": name, "module": module, "error": ""}
                if not module.isidentifier() or keyword.iskeyword(module):
                    row["error"] = "invalid Python import name"
                elif module in namespace or module in reserved or module in sys.modules:
                    row["error"] = f"{module} is already in use in this kernel"
                else:
                    try:
                        namespace[module] = _import_package(module, path)
                    except (Exception, SystemExit) as exc:
                        row["error"] = f"{type(exc).__name__}: {exc}"[:512]
                        namespace[module] = UnavailableSkill(name, row["error"])
                    reserved.add(module)
                self._results[path] = row
            rows.append(self._results[path])
        return rows


def _import_package(name: str, path: str) -> Any:
    # Load the exact selected package, including relative imports. Never add a
    # project directory to sys.path or fall back to a same-named distribution.
    spec = importlib.util.spec_from_file_location(
        name, path, submodule_search_locations=[str(Path(path).parent)]
    )
    if spec is None or spec.loader is None:
        raise ImportError(path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    try:
        spec.loader.exec_module(module)
    except BaseException:
        sys.modules.pop(name, None)
        raise
    return module
