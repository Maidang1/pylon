from __future__ import annotations

import asyncio
from collections.abc import Mapping, Sequence
from types import EllipsisType
from typing import Any

from .agent_family import (
    RLMChildResult, RLMSendReceipt, RLMSpawnHandle, Row, SessionTranscript, SubagentControls, _selector,
)
from .bash import BashRunner
from .board import BoardSDK
from .factory import FactorySDK
from .harness import HarnessSDK
from .inbox import InboxSDK
from .host_bridge import HostBridge
from .display import DisplaySDK
from .session_controls import SessionControls


class RlmSDK(SessionControls, SubagentControls, HostBridge):
    def __init__(self, rpc: Any, *, shell=None, display: DisplaySDK | None = None) -> None:
        self._display = display if display is not None else DisplaySDK()
        self._rpc = rpc
        self.bash = BashRunner(rpc, shell)
        self.board = BoardSDK(rpc)
        self.harness = HarnessSDK(rpc)
        self.inbox = InboxSDK(rpc)
        self.session = SessionTranscript(rpc)

    def get_harness_state(self, state_dir=None, *, global_=False, **kwargs):
        """Read this session's continual harness or explicitly select the user store."""
        return self.harness.get_harness_state(state_dir, global_=global_, **kwargs)

    @property
    def factory(self) -> FactorySDK:
        sdk = FactorySDK(self, self._rpc)
        sdk._library.harness = self.harness
        return sdk

    def persistent_shells(self):
        """Reattach this session's persistent Bash handles, oldest first."""
        return self.bash.persistent_shells()

    async def gather(self, tasks: list[dict[str, Any] | str]) -> list[RLMChildResult]:
        """Run tasks in parallel, serializing overlapping sibling owned_paths.

        Each entry is a string or a dict with task and optional spawn fields
        (name, agent, model, contract, constraints, owned_paths, success_criteria,
        verify). Results follow input order.
        """
        rows = await self._rpc.host_call_async("rlm.gather", {"tasks": tasks})
        return [RLMChildResult(row) for row in rows] if isinstance(rows, list) else rows

    async def spawn(
        self, task: str | None = None, name: str | None = None, background: bool = True,
        agent: str | None = None, model: str | None = None,
        *, prompt: str | None = None, thinking: str | None = None, subagent_effort: str | None = None,
        contract: str | None = None, constraints: list[str] | None = None,
        owned_paths: list[str] | None = None, success_criteria: list[str] | None = None,
        verify: str | None = None, _factory_context: dict | None = None,
    ) -> RLMSpawnHandle | RLMChildResult:
        """Start a subagent, or wait for its result with background=False.

        Supply a contract, constraints and success criteria for the child's prompt.
        owned_paths limits SDK writes to workspace-relative files or directories.
        [] forbids SDK writes. A nested worker inherits its parent's scope.
        verify is a shell command checked by the host after the child finishes.
        Inspect ok and verification.passed in the returned or collected result.
        """
        if (task is None) == (prompt is None):
            raise TypeError("spawn needs exactly one of task or prompt")
        task = prompt if task is None else task
        if not isinstance(task, str):
            raise TypeError("task or prompt must be a string")
        args: dict[str, Any] = {"task": task, "name": name, "background": background}
        for key, value in (("model", model), ("thinking", thinking), ("subagent_effort", subagent_effort)):
            if value is not None:
                if not isinstance(value, str):
                    raise TypeError(f"{key} must be a string")
                if not value.strip():
                    raise ValueError(f"{key} must not be empty")
                args[key] = value
        if agent is not None:
            args["agent"] = agent
        for key, value in (
            ("contract", contract), ("constraints", constraints), ("owned_paths", owned_paths),
            ("success_criteria", success_criteria), ("verify", verify),
        ):
            if value is not None:
                args[key] = value
        if _factory_context is not None:
            args["factory_context"] = _factory_context
        row = await self._rpc.host_call_async("rlm.spawn", args)
        if not isinstance(row, dict):
            return row
        return RLMSpawnHandle(row) if background else RLMChildResult(row)

    async def spawn_many(
        self, specs: Sequence[Mapping[str, Any]], *, max_concurrency: int = 8,
    ) -> list[RLMSpawnHandle]:
        """Submit named background children and return handles in input order.

        Each spec needs name and either task or prompt. The limit applies to
        spawn requests. The host still schedules the admitted children.
        """
        if isinstance(specs, (str, bytes)) or not isinstance(specs, Sequence):
            raise TypeError("specs must be a sequence of mappings")
        if isinstance(max_concurrency, bool) or not isinstance(max_concurrency, int) or max_concurrency < 1:
            raise TypeError("max_concurrency must be an int of at least 1")
        if not specs:
            raise ValueError("specs must not be empty")

        # Check the whole batch before sending anything. Path, agent and
        # permission checks still go through the ordinary spawn call.
        strings = ("agent", "model", "thinking", "subagent_effort", "contract", "verify")
        lists = ("constraints", "owned_paths", "success_criteria")
        allowed = {"name", "task", "prompt", *strings, *lists}
        names: set[str] = set()
        batch = []
        for i, spec in enumerate(specs):
            if not isinstance(spec, Mapping):
                raise TypeError(f"specs[{i}] must be a mapping")
            if unknown := spec.keys() - allowed:
                raise TypeError(f"specs[{i}] has unknown spawn kwargs: {unknown}")
            if ("task" in spec) == ("prompt" in spec):
                raise TypeError(f"specs[{i}] needs exactly one of task or prompt")
            args = dict(spec)
            if "prompt" in args:
                args["task"] = args.pop("prompt")
            if not isinstance(args["task"], str):
                raise TypeError(f"specs[{i}] task or prompt must be a str")
            name = args.get("name")
            if not isinstance(name, str) or not name.strip():
                raise TypeError(f"specs[{i}] name must be a non-empty str")
            if name.strip() in names:
                raise ValueError(f"specs[{i}] duplicates the spawn name {name.strip()!r}")
            names.add(name.strip())
            for key in strings:
                if args.get(key) is not None and not isinstance(args[key], str):
                    raise TypeError(f"specs[{i}] {key} must be a str")
                if key in ("model", "thinking", "subagent_effort") and args.get(key) is not None and not args[key].strip():
                    raise ValueError(f"specs[{i}] {key} must not be empty")
            for key in lists:
                value = args.get(key)
                if value is not None and (not isinstance(value, list) or not all(isinstance(v, str) for v in value)):
                    raise TypeError(f"specs[{i}] {key} must be a list of strings")
            batch.append(args)

        pending = iter(enumerate(batch))
        handles: dict[int, RLMSpawnHandle] = {}
        stopped = False

        async def submit() -> None:
            nonlocal stopped
            for index, args in pending:
                if stopped:
                    return
                try:
                    handles[index] = await self.spawn(**args)
                except BaseException:
                    # Stop peers before gather gets its next event loop turn.
                    stopped = True
                    raise

        workers = [asyncio.create_task(submit()) for _ in range(min(max_concurrency, len(batch)))]
        try:
            await asyncio.gather(*workers)
        except BaseException:
            for worker in workers:
                worker.cancel()
            await asyncio.gather(*workers, return_exceptions=True)
            raise
        return [handles[i] for i in range(len(batch))]

    async def wait(self, task_id: str | dict[str, Any]) -> RLMChildResult:
        return RLMChildResult(await self._rpc.host_call_async("rlm.wait", {"id": _selector(task_id)}))

    async def collect(
        self, task_ids: str | dict[str, Any] | Sequence[str | dict[str, Any]] | None = None, *,
        targets: str | dict[str, Any] | Sequence[str | dict[str, Any]] | None | EllipsisType = ...,
        timeout_ms: int = 0, wait_any: bool = False,
    ) -> list[RLMChildResult]:
        """Snapshot direct children by name, ID or handle. Use targets=None
        or targets=[] to include saved children after restart. With a positive
        timeout, wait for all or (wait_any=True) the first to settle. Always
        return the full selection, including queued and running children.
        """
        if not isinstance(wait_any, bool):
            raise TypeError("wait_any must be bool")
        if type(timeout_ms) is not int or timeout_ms < 0:
            raise TypeError("InvalidTimeout: timeout_ms must be a non-negative int")
        if targets is not ...:
            if task_ids is not None:
                raise TypeError("use either task_ids or targets")
            all_retained = targets is None or (isinstance(targets, (tuple, list)) and not targets)
            task_ids = await self.list_subagents() if all_retained else targets
        if isinstance(task_ids, (str, dict)):
            task_ids = [task_ids]
        if task_ids is not None:
            if not isinstance(task_ids, (list, tuple)):
                raise TypeError("expected a child selector or a list of selectors")
            task_ids = [_selector(t) for t in task_ids]
        args: dict[str, Any] = {"task_ids": task_ids, "timeout_ms": timeout_ms}
        if wait_any:
            args["wait_any"] = True
        rows = await self._rpc.host_call_async("rlm.collect", args)
        return [RLMChildResult(row) for row in rows]

    async def messages(
        self, *, task_id: str | dict[str, Any] | None = None, role: str | None = None,
        start: int = -10, limit: int = 10,
    ) -> list[dict[str, Any]]:
        """Read current-branch messages from this session or one direct child."""
        if task_id is not None:
            task_id = _selector(task_id)
        return await self._rpc.host_call_async(
            "rlm.messages", {"task_id": task_id, "role": role, "start": start, "limit": limit}
        )

    async def agents(self, *, include_external: bool = False, include_status: bool = False) -> list[dict[str, Any]]:
        """List family members. A root can also list same-workspace roots,
        including saved sessions, with include_external=True.
        """
        if not isinstance(include_external, bool) or not isinstance(include_status, bool):
            raise TypeError("include_external and include_status must be bool")
        args = {"include_external": True} if include_external else {}
        if include_status:
            args["include_status"] = True
        return [Row(row) for row in await self._rpc.host_call_async("rlm.agents", args)]

    async def send(self, target: str | dict[str, Any], message: str, *, delivery_mode: str = "steer") -> RLMSendReceipt:
        """Queue a follow-up in a child's existing conversation, or message a family member.

        Use a task id from spawn/agents, "child:<name>", or "parent". A completed
        child can resume after a restart. The receipt contains session_id
        and delivery ("queued" for a subagent, "inbox" for a root). Subagent turns run
        in FIFO order; wait/collect from the owner observes the latest result. The
        conversation survives between turns; child Python variables do not.

        A root can also send to another root in its workspace by session ID,
        unique title or the session:<id> returned by agents(include_external=True).
        The recipient gets durable unread mail. Its notice steers at the next
        model boundary or waits for a new turn with delivery_mode="follow_up".
        """
        if delivery_mode not in ("steer", "follow_up"):
            raise ValueError("delivery_mode must be 'steer' or 'follow_up'")
        args = {"target": _selector(target), "message": message}
        if delivery_mode != "steer":
            args["delivery_mode"] = delivery_mode
        return RLMSendReceipt(await self._rpc.host_call_async("rlm.send", args))
