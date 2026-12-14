"""Host-backed continual harness entries. No state directory is inferred from cwd or HOME."""
from __future__ import annotations

import json
import math
import re
import unicodedata
from dataclasses import asdict, dataclass, field
from functools import partialmethod
from pathlib import Path
from typing import Any

from .factory_runtime import FactoryRegistry

_KINDS = ("prompt", "memory", "skill", "subagent")
_CJK = re.compile(r"[\u3040-\u30ff\u3400-\u9fff\uac00-\ud7af\uf900-\ufaff\U00020000-\U0002fa1f]")


@dataclass
class HarnessEntry:
    id: str
    kind: str
    title: str
    content: str
    path: str = "general"
    scope: str = "local"
    reference: dict[str, Any] = field(default_factory=dict)
    arguments: dict[str, Any] = field(default_factory=dict)
    metadata: dict[str, Any] = field(default_factory=dict)
    source: str = "agent"
    created_at: str = ""
    updated_at: str = ""
    version: int = 1


@dataclass
class RefinementEvent:
    id: str
    trigger: str
    changes: list[str]
    evidence: str
    outcome: str
    created_at: str


def _slug(title: str, kind: str) -> str:
    return (re.sub(r"[\W_]+", "_", title.strip().lower()).strip("_") or kind)[:80]


def _terms(query: str) -> set[str]:
    terms = set()
    token = ""
    cjk = False
    for ch in query.lower() + " ":
        word = ch.isalnum() or unicodedata.category(ch).startswith("M")
        wide = bool(_CJK.match(ch))
        if token and (not word or wide != cjk):
            if cjk:
                terms.update(token[i:i + 2] for i in range(max(1, len(token) - 1)))
            elif len(token) >= (3 if token.isascii() else 2):
                terms.add(token)
            token = ""
        if word:
            token += ch
            cjk = wide
    return terms


class HarnessState(FactoryRegistry):
    """A session-bound view. Each read sees edits made by the daemon or another kernel."""

    def __init__(self, rpc: Any, *, global_: bool = False) -> None:
        self._rpc = rpc
        self.scope = "global" if global_ else "local"
        self._global_view = None

    def _scope(self, global_: bool, kwargs: dict[str, Any]) -> str:
        global_ = kwargs.pop("global", global_)
        if kwargs:
            raise TypeError(f"Unexpected argument {next(iter(kwargs))!r}")
        if not isinstance(global_, bool):
            raise TypeError("global_ must be a bool")
        return "global" if global_ else self.scope

    def _route(self, kind, id, global_, kwargs):
        if kind not in (*_KINDS, "factory"):
            raise ValueError(f"unknown harness kind {kind!r}")
        scope = self._scope(global_, kwargs)
        if not isinstance(id, str) or not id.strip():
            raise ValueError("id must be a nonempty string")
        prefix, sep, bare = id.partition(":")
        if sep and bare and prefix in ("local", "global"):
            if prefix == "local" and scope == "global":
                raise ValueError("Cannot address a local: entry from global scope")
            if prefix == "global":
                scope = "global"
            id = bare
        if kind == "factory" and scope == "global":
            raise ValueError("Factory runtime entries are session-local")
        return scope, id

    def get_harness_state(self, state_dir=None, *, global_=False, **kwargs):
        scope = self._scope(global_, kwargs)
        if scope == self.scope:
            view = self
        else:
            if self._global_view is None:
                self._global_view = HarnessState(self._rpc, global_=True)
            view = self._global_view
        # Reacquisition also checks the live host switch, even for cached views.
        bound = view.file_path.parent
        if state_dir is not None and Path(state_dir).expanduser().resolve() != bound.resolve():
            raise ValueError("The daemon binds the harness directory to the selected scope")
        return view

    def _snapshot(self, scope):
        return self._rpc.host_call_sync("harness.snapshot", {"scope": scope})

    def _spec_call(self, action, **kwargs):
        if self.scope == "global":
            raise ValueError("Factory runtime entries are session-local")
        return super()._spec_call(action, **kwargs)

    @property
    def file_path(self) -> Path:
        return Path(self._snapshot(self.scope)["file_path"])

    @property
    def entries(self):
        snapshot = self._snapshot(self.scope)
        groups = {kind: {key: HarnessEntry(**value) for key, value in snapshot["entries"][kind].items()}
                  for kind in _KINDS}
        # Older daemons don't advertise the root-only Factory registry. Keep
        # ordinary reads independent of it. Explicit list("factory") still works.
        groups["factory"] = {row.id: row for row in super().list("factory")} if snapshot.get("factory_registry") else {}
        return groups

    @property
    def refinements(self):
        return [RefinementEvent(**row) for row in self._snapshot(self.scope)["refinements"]]

    def snapshot(self, *, global_=False, **kwargs):
        scope = self._scope(global_, kwargs)
        data = self._snapshot(scope)
        if data.pop("factory_registry", False):
            data["entries"]["factory"] = {row.id: asdict(row) for row in super().list("factory")}
        return data

    def get(self, kind, id, *, global_=False, **kwargs):
        scope, key = self._route(kind, id, global_, kwargs)
        if kind == "factory":
            return super().get(kind, key)
        item = self._snapshot(scope)["entries"][kind].get(key)
        return HarnessEntry(**item) if item is not None else None

    def list(self, kind=None, *, global_=False, **kwargs):
        scope = self._scope(global_, kwargs)
        if kind == "factory":
            return super().list(kind) if scope == "local" else []
        if kind is not None and kind not in _KINDS:
            raise ValueError(f"unknown harness kind {kind!r}")
        snapshot = self._snapshot(scope)
        groups = snapshot["entries"]
        rows = [HarnessEntry(**item) for group in ((kind,) if kind else _KINDS) for item in groups[group].values()]
        if kind is None and snapshot.get("factory_registry"):
            rows.extend(super().list("factory"))
        return sorted(rows, key=lambda row: (row.kind, row.path, row.title, row.id))

    def _edit(self, action, kind, id, title, content, *, path=None, reference=None, arguments=None,
              metadata=None, source="agent", global_=False, **kwargs):
        scope, key = self._route(kind, id, global_, kwargs)
        if kind == "factory":
            raise ValueError("Use create_factory or update_factory with a validated DAG or machine")
        if not all(isinstance(x, str) and x.strip() for x in (title, content, source)):
            raise ValueError("title, content and source must be nonempty strings")
        if path is not None and (not isinstance(path, str) or not path.strip()):
            raise ValueError("path must be a nonempty string")
        if any(v is not None and not isinstance(v, dict) for v in (reference, arguments, metadata)):
            raise TypeError("reference, arguments and metadata must be dictionaries")
        if kind == "skill" and action == "update" and reference is None:
            current = self.get(kind, key, global_=scope == "global")
            if current is not None:
                reference = current.reference
        payload = dict(scope=scope, action=action, kind=kind, id=key, title=title, content=content,
                       path=path, reference=reference, arguments=arguments, metadata=metadata, source=source,
                       summary=title, reason=f"{source} requested {action} of {kind} {key}")
        return HarnessEntry(**self._rpc.host_call_sync("harness.edit", payload))

    def create(self, kind, title, content, *, id=None, **kwargs):
        return self._edit("create", kind, _slug(title, kind) if id is None else id, title, content, **kwargs)

    def update(self, kind, id, title, content, **kwargs):
        return self._edit("update", kind, id, title, content, **kwargs)

    def upsert(self, kind, title, content, *, id=None, global_=False, **kwargs):
        key = _slug(title, kind) if id is None else id
        global_ = kwargs.pop("global", global_)
        action = "update" if self.get(kind, key, global_=global_) else "create"
        return self._edit(action, kind, key, title, content, global_=global_, **kwargs)

    def delete(self, kind, id, *, global_=False, **kwargs):
        scope, key = self._route(kind, id, global_, kwargs)
        if kind == "factory":
            return self.delete_factory(key)
        return self._rpc.host_call_sync("harness.edit", {
            "scope": scope, "action": "delete", "kind": kind, "id": key, "reason": f"Delete {kind} {key}",
        })

    create_memory = partialmethod(create, "memory")
    update_memory = partialmethod(update, "memory")
    delete_memory = partialmethod(delete, "memory")
    create_prompt_note = partialmethod(create, "prompt")
    update_prompt_note = partialmethod(update, "prompt")
    delete_prompt_note = partialmethod(delete, "prompt")
    create_skill = partialmethod(create, "skill")
    update_skill = partialmethod(update, "skill")
    delete_skill = partialmethod(delete, "skill")
    create_subagent = partialmethod(create, "subagent")
    update_subagent = partialmethod(update, "subagent")
    delete_subagent = partialmethod(delete, "subagent")

    def search(self, query, kind=None, limit=10, *, global_=False, **kwargs):
        if not isinstance(query, str):
            raise TypeError("query must be a string")
        if type(limit) is not int or limit < 1:
            raise TypeError("limit must be a positive integer")
        rows = self.list(kind, global_=global_, **kwargs)
        scores = [0.0] * len(rows)
        fields = [(r.title.lower(), r.content.lower(), f"{r.path} {r.id}".lower()) for r in rows]
        for term in sorted(_terms(query)):
            counts = [sum(term in field for field in group) for group in fields]
            frequency = sum(bool(count) for count in counts)
            if frequency:
                weight = math.log1p(len(rows) / frequency)
                for i, count in enumerate(counts):
                    if count:
                        scores[i] += weight * (1 + 0.5 * (count - 1))
        indices = sorted(range(len(rows)), key=lambda i: (scores[i], getattr(rows[i], "updated_at", "")), reverse=True)
        return [rows[i] for i in indices if scores[i] > 0][:limit]

    def record_refinement(self, trigger, changes, *, evidence="", outcome="", id=None, global_=False, **kwargs):
        scope = self._scope(global_, kwargs)
        changes = [changes] if isinstance(changes, str) else changes
        if not isinstance(changes, list) or not changes or not all(isinstance(x, str) and x.strip() for x in changes):
            raise ValueError("changes must contain nonempty strings")
        if not isinstance(trigger, str) or not trigger.strip() or not isinstance(evidence, str) or not isinstance(outcome, str):
            raise ValueError("trigger must be nonempty and evidence and outcome must be strings")
        if id is not None and (not isinstance(id, str) or not id.strip()):
            raise ValueError("id must be a nonempty string")
        return RefinementEvent(**self._rpc.host_call_sync("harness.edit", {
            "action": "record", "scope": scope, "id": id, "trigger": trigger,
            "changes": changes, "evidence": evidence, "outcome": outcome,
        }))

    def plan_refinement(self, observation, *, failing_component="", next_step=""):
        plan = [f"Investigate {failing_component or 'the observed behavior'}: {observation}",
                "Choose the smallest applicable harness change.", "Verify the change and record its outcome."]
        if next_step:
            plan.append(f"Next check: {next_step}")
        return plan

    def overview(self, *, max_entries_per_kind=20, global_=False, **kwargs):
        scope = self._scope(global_, kwargs)
        rows = self.list(global_=scope == "global")
        snapshot = self._snapshot(scope)
        lines = [f"Harness state ({scope}): {snapshot['file_path']}"]
        for kind in (*_KINDS, "factory"):
            group = [r for r in rows if r.kind == kind]
            lines.append(f"{kind}: {len(group)}")
            for row in group[:max_entries_per_kind]:
                line = f"[{scope}:{row.id}] {row.title} ({row.path}, v{row.version})"
                if kind == "skill":
                    for key in ("reference", "arguments"):
                        if value := getattr(row, key):
                            line += f" {key}=" + json.dumps(value, ensure_ascii=False, sort_keys=True)[:120]
                lines.append(line + ": " + " ".join(row.content.split())[:120])
            if len(group) > max_entries_per_kind:
                lines.append(f"  +{len(group) - max_entries_per_kind} more")
        events = snapshot["refinements"]
        lines.append(f"refinements: {len(events)}")
        lines.extend(f"[{e['id']}] {e['trigger']}: {', '.join(e['changes'])}" for e in events[-5:])
        return "\n".join(lines)
