from __future__ import annotations

from typing import Any


class RlmSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def gather(self, tasks: list[dict[str, Any] | str]) -> list[dict[str, Any]]:
        """Run subagents in parallel; each task is a string or {'task': ..., 'name': ...}."""
        return await self._rpc.host_call_async("rlm.gather", {"tasks": tasks})

    async def spawn(
        self, task: str, name: str | None = None, background: bool = True
    ) -> dict[str, Any]:
        """Start a subagent. With background=False this waits and returns its result."""
        return await self._rpc.host_call_async(
            "rlm.spawn", {"task": task, "name": name, "background": background}
        )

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
