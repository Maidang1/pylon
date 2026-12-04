from __future__ import annotations

from typing import Any, Optional


class SkillsSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def list(self) -> list[dict[str, Any]]:
        return self._rpc.host_call_sync("skills.list", {})

    async def invoke(self, name: str, args: Optional[str] = None) -> Any:
        payload: dict[str, Any] = {"name": name}
        if args is not None:
            payload["args"] = args
        return await self._rpc.host_call_async("skills.invoke", payload)
