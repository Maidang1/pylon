from __future__ import annotations

from typing import Any


class ShSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def run(self, cmd: str, cwd: str | None = None) -> dict[str, Any]:
        return self._rpc.host_call_sync("sh.run", {"cmd": cmd, "cwd": cwd})

    def bg(self, cmd: str, cwd: str | None = None, name: str | None = None) -> dict[str, Any]:
        return self._rpc.host_call_sync("sh.bg", {"cmd": cmd, "cwd": cwd, "name": name})
