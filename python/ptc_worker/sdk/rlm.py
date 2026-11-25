from __future__ import annotations

from typing import Any


class RlmSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    async def gather(self, tasks: list[dict[str, Any] | str]) -> list[dict[str, Any]]:
        return await self._rpc.host_call_async("rlm.gather", {"tasks": tasks})

    async def spawn(
        self, task: str, name: str | None = None, background: bool = True
    ) -> dict[str, Any]:
        return await self._rpc.host_call_async(
            "rlm.spawn", {"task": task, "name": name, "background": background}
        )
