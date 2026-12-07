from __future__ import annotations

import shlex
import sys
from typing import Any, Optional

from .sh import ShSDK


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

    def run(self, name: str, *args: str, timeout: int = 120) -> dict[str, Any]:
        """Run a personal skill's run.py with literal argv in the workspace."""
        skill = next((skill for skill in self.list() if skill["name"] == name), None)
        if skill is None:
            raise ValueError(f"Skill {name!r} is unavailable to the model")
        path = skill.get("entrypoint")
        if not path:
            raise ValueError(f"Skill {name!r} has no personal run.py entry point")
        cmd = shlex.join([sys.executable, "-I", "-B", path, *args])
        return ShSDK(self._rpc).run(cmd, timeout=timeout)
