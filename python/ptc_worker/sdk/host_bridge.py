"""Prime skill entry points over the existing per-cell host connection."""

from __future__ import annotations

from typing import Any

from .agent_family import RLMChildResult, _selector


def _request(name, payload):
    if not isinstance(name, str) or not name.strip():
        raise TypeError("request_type must be a nonempty string")
    if payload is not None and not isinstance(payload, dict):
        raise TypeError("payload must be a dict or None")
    args = dict(payload or {})
    if name in ("rlm.run", "rlm.create_session"):
        options = args.pop("kwargs", {})
        if not isinstance(options, dict):
            raise TypeError("kwargs must be a dict")
        args.update(options)
        if name == "rlm.run":
            unsupported = set(args) - {"prompt", "name", "model", "thinking", "subagentEffort", "subagent_effort"}
            if unsupported:
                raise ValueError(f"Unsupported rlm.run options: {sorted(unsupported)}")
            args["task"] = args.pop("prompt")
            args["background"] = True
            if "subagentEffort" in args:
                args["subagent_effort"] = args.pop("subagentEffort")
            name = "rlm.spawn"
    elif name == "rlm.collect" and "targets" in args:
        targets = args.pop("targets")
        if targets is not None and not isinstance(targets, (list, tuple)):
            raise TypeError("targets must be a list or None")
        args["task_ids"] = [_selector(target) for target in targets] if targets else None
    elif name == "rlm.inbox.read":
        for key, native in (("class", "inbox_class"), ("sinceMs", "since_ms"), ("beforeMs", "before_ms")):
            if key in args:
                args[native] = args.pop(key)
    return name, args


def _subagent(row):
    activity = row.get("activity")
    if isinstance(activity, str):
        return {**row, "activity": {"kind": activity}}
    return row


def _reply(name, data):
    if name == "rlm.run":
        return {**data, "rlm_child_id": data["id"]}
    if name == "rlm.list_subagents":
        return {"subagents": [_subagent(row) for row in data["subagents"]]}
    if name == "rlm.delete_subagent":
        return {"subagent": _subagent(data["subagent"])}
    if name == "rlm.collect":
        results = []
        for row in data:
            result = RLMChildResult(row)
            results.append({
                **row, "rlm_child_id": result.rlm_child_id, "status": result.status,
                "session_name": row.get("name"),
                "answer_text": result.answer_text, "answer_preview": result.answer_preview, "error": result.error,
            })
        return {"results": results}
    if name == "rlm.inbox.count":
        return {**data, "oldestArrivedAtMs": data.get("oldest_arrived_at_ms")}
    if name == "rlm.inbox.read":
        return {"messages": [
            {
                "id": row["id"], "class": row["inbox_class"], "arrivedAtMs": row["arrived_at_ms"],
                "sender": row["sender"], "text": row["message"],
                "meta": {k: row[k] for k in ("sender_session_id", "sender_kind") if k in row},
            }
            for row in data
        ]}
    return data


def install_kernel_module(sdk):
    """Expose the live session to imported skills in this worker process only."""
    import sys
    from types import ModuleType

    from .agent_family import RLMSpawnHandle, RLMSubagent
    from .bash import BashHandle, BashResult
    from .continual_harness import HarnessEntry, HarnessState, RefinementEvent
    from .session_controls import Model, ProgressReceipt, SessionHandle
    from ..rpc import McpToolError

    module = ModuleType("rlm", "This Python worker's Pylon session.")
    module.rlm = sdk
    module.__getattr__ = sdk.__getattribute__
    module.__path__ = []
    for cls in (RLMSpawnHandle, RLMSubagent, RLMChildResult, BashHandle, BashResult,
                HarnessEntry, HarnessState, RefinementEvent, McpToolError):
        setattr(module, cls.__name__, cls)
    module.RLMModel = Model
    module.RLMProgressNoteResult = ProgressReceipt
    module.RLMCreateSessionHandle = SessionHandle
    sys.modules["rlm"] = module

    # Importing a skill never opens another kernel or creates another board.
    board_module = ModuleType("rlm.board")
    board_module.board = sdk.board
    board_module.__getattr__ = sdk.board.__getattribute__
    sys.modules["rlm.board"] = board_module


class HostBridge:
    async def host_request(self, request_type: str, payload: dict[str, Any] | None = None) -> Any:
        """Send a request with this cell's identity, policy and cancellation token."""
        name, args = _request(request_type, payload)
        if name == "rlm.collect" and args.get("task_ids") is None:
            args["task_ids"] = [_selector(row) for row in await self.list_subagents()]
        data = await self._rpc.host_call_async(name, args)
        return _reply(request_type, data)

    def host_request_sync(self, request_type: str, payload: dict[str, Any] | None = None) -> Any:
        """Blocking form for synchronous skill functions."""
        name, args = _request(request_type, payload)
        if name == "rlm.collect" and args.get("task_ids") is None:
            retained = self._rpc.host_call_sync("rlm.list_subagents", {})
            args["task_ids"] = [_selector(row) for row in retained["subagents"]]
        return _reply(request_type, self._rpc.host_call_sync(name, args))

    def emit(self, data: dict[str, Any]) -> None:
        """Render one MIME bundle through the current cell's display and output."""
        self._display.emit(data)
