from __future__ import annotations

from typing import Any


class SearchSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def glob(self, pattern: str) -> list[str]:
        return self._rpc.host_call_sync("search.glob", {"pattern": pattern})

    def rg(self, query: str, path: str = ".") -> list[dict[str, Any]]:
        return self._rpc.host_call_sync("search.rg", {"query": query, "path": path})
