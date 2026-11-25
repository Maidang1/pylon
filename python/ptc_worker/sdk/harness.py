from __future__ import annotations

from typing import Any


class HarnessSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def list_skills(self) -> list[dict[str, Any]]:
        return self._rpc.host_call_sync("harness.list_skills", {})

    def load_skill(self, name: str) -> str:
        return self._rpc.host_call_sync("harness.load_skill", {"name": name})

    def read_memory(self) -> str:
        return self._rpc.host_call_sync("harness.read_memory", {})

    def propose_refine(self) -> list[dict[str, Any]]:
        return self._rpc.host_call_sync("harness.propose_refine", {})
