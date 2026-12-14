"""Read a model prompt map with Python's standard TOML parser in isolated mode."""
import fnmatch
import json
from pathlib import Path
import sys
import tomllib


def resolve(root, selector, shipped):
    path = root / "model-prompts.toml"
    doc = {}
    if path.exists():
        if not path.is_file():
            raise ValueError("expected a regular model-prompts.toml")
        doc = tomllib.loads(path.read_text(encoding="utf-8"))
    rules = doc.get("rule", [])
    if doc.keys() - {"rule"} or not isinstance(rules, list):
        raise ValueError("expected [[rule]] sections")
    rules = [{"match": [item["prefix"] + "*"], "files": [item["file"]]} for item in shipped] + rules
    defaults = {item["file"]: item["text"] for item in shipped}
    parts = selector.lower().split("/")
    sections = {}
    included = {}
    for i, rule in enumerate(rules, 1):
        if not isinstance(rule, dict) or rule.keys() != {"match", "files"}:
            raise ValueError(f"rule {i} requires match and files")
        for field in rule.values():
            if not isinstance(field, list) or any(not isinstance(x, str) for x in field):
                raise ValueError(f"rule {i} requires lists of strings")
        applies = False
        for pattern in rule["match"]:
            if pattern.count("[") != pattern.count("]"):
                raise ValueError(f"invalid glob in rule {i}")
            segments = pattern.lower().split("/")
            if len(segments) <= len(parts) and all(
                fnmatch.fnmatchcase(item, glob)
                for item, glob in zip(parts[-len(segments):], segments)
            ):
                applies = True
        for raw in rule["files"]:
            name = Path(raw)
            if not raw or name.is_absolute() or ".." in name.parts:
                raise ValueError(f"expected a relative file in rule {i}")
            file = (root / name).resolve()
            if not file.is_relative_to(root):
                raise ValueError(f"{name} resolves outside PYLON_HOME")
            if file not in sections:
                if not file.exists() and str(name) in defaults:
                    sections[file] = defaults[str(name)]
                elif file.is_file():
                    sections[file] = file.read_text(encoding="utf-8").strip()
                else:
                    raise ValueError(f"{name} must be a regular file under PYLON_HOME")
            if applies:
                included[file] = sections[file]
    return "\n\n".join(included.values())


try:
    print(json.dumps({"text": resolve(Path(sys.argv[1]).resolve(), sys.argv[2], json.loads(sys.argv[3]))}))
except (ValueError, OSError, RuntimeError) as exc:
    print(json.dumps({"error": str(exc)}))
