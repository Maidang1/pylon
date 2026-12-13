from __future__ import annotations

from typing import Any

from .factory import FactorySDK


class RlmSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    @property
    def factory(self) -> FactorySDK:
        return FactorySDK(self, self._rpc)

    async def gather(self, tasks: list[dict[str, Any] | str]) -> list[dict[str, Any]]:
        """Run tasks in parallel, serializing overlapping sibling owned_paths.

        Each entry is a string or a dict with task and optional spawn fields
        (name, agent, model, contract, constraints, owned_paths, success_criteria,
        verify). Results follow input order.
        """
        return await self._rpc.host_call_async("rlm.gather", {"tasks": tasks})

    async def spawn(
        self, task: str, name: str | None = None, background: bool = True,
        agent: str | None = None, model: str | None = None,
        *, contract: str | None = None, constraints: list[str] | None = None,
        owned_paths: list[str] | None = None, success_criteria: list[str] | None = None,
        verify: str | None = None, _factory_context: dict | None = None,
    ) -> dict[str, Any]:
        """Start a subagent, or wait for its result with background=False.

        Supply a contract, constraints and success criteria for the child's prompt.
        owned_paths limits SDK writes to workspace-relative files or directories.
        [] forbids SDK writes. A nested worker inherits its parent's scope.
        verify is a shell command checked by the host after the child finishes.
        Inspect ok and verification.passed in the returned or collected result.
        """
        args: dict[str, Any] = {"task": task, "name": name, "background": background}
        if agent is not None:
            args["agent"] = agent
        if model is not None:
            args["model"] = model
        for key, value in (
            ("contract", contract), ("constraints", constraints), ("owned_paths", owned_paths),
            ("success_criteria", success_criteria), ("verify", verify),
        ):
            if value is not None:
                args[key] = value
        if _factory_context is not None:
            args["factory_context"] = _factory_context
        return await self._rpc.host_call_async("rlm.spawn", args)

    async def wait(self, task_id: str) -> dict[str, Any]:
        return await self._rpc.host_call_async("rlm.wait", {"id": task_id})

    async def collect(
        self, task_ids: list[str] | None = None, *, timeout_ms: int = 0
    ) -> list[dict[str, Any]]:
        """Snapshot direct children. A positive timeout waits for all selected tasks."""
        return await self._rpc.host_call_async(
            "rlm.collect", {"task_ids": task_ids, "timeout_ms": timeout_ms}
        )

    async def messages(
        self, *, task_id: str | None = None, role: str | None = None,
        start: int = -10, limit: int = 10,
    ) -> list[dict[str, Any]]:
        """Read current-branch messages from this session or one direct child."""
        return await self._rpc.host_call_async(
            "rlm.messages", {"task_id": task_id, "role": role, "start": start, "limit": limit}
        )

    async def agents(self) -> list[dict[str, str]]:
        """List message targets with id, session_id and relationship (parent/sibling/child)."""
        return await self._rpc.host_call_async("rlm.agents", {})

    async def send(self, target: str, message: str) -> dict[str, str]:
        """Queue a follow-up in a child's existing conversation, or message a family member.

        Use a task id from spawn/agents, or "parent". The receipt contains session_id
        and delivery ("queued" for a subagent, "inbox" for a root). Subagent turns run
        in FIFO order; wait/collect from the owner observes the latest result. The
        conversation survives between turns; child Python variables do not.
        """
        return await self._rpc.host_call_async("rlm.send", {"target": target, "message": message})

    async def inbox(self) -> list[dict[str, str]]:
        """Drain messages addressed to this root, oldest first (sender_session_id, message)."""
        return await self._rpc.host_call_async("rlm.inbox", {})
