from __future__ import annotations

from typing import Any


class ShSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def run(self, cmd: str, cwd: str | None = None, timeout: int = 120) -> dict[str, Any]:
        """Run a shell command (killed with its process group after `timeout` seconds)."""
        return self._rpc.host_call_sync("sh.run", {"cmd": cmd, "cwd": cwd, "timeout": timeout})

    def bg(self, cmd: str, cwd: str | None = None, name: str | None = None) -> dict[str, Any]:
        """Start a background command; output goes to a log file (see bg_status)."""
        return self._rpc.host_call_sync("sh.bg", {"cmd": cmd, "cwd": cwd, "name": name})

    def bg_status(self, task_id: str) -> dict[str, Any]:
        return self._rpc.host_call_sync("sh.bg_status", {"id": task_id})
