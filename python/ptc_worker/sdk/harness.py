from __future__ import annotations

from typing import Any


class HarnessSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def read_memory(self) -> str:
        return self._rpc.host_call_sync("harness.read_memory", {})

    def instructions_for(self, directory: str) -> str:
        """Additional instructions from workspace descendants, outermost first."""
        return self._rpc.host_call_sync("harness.instructions_for", {"directory": directory})
