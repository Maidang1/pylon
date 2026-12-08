from __future__ import annotations

from typing import Any


class SearchSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def glob(self, pattern: str) -> list[str]:
        return self._rpc.host_call_sync("search.glob", {"pattern": pattern})

    def rg(self, query: str, path: str = ".") -> list[dict[str, Any]]:
        """Search files for `query` under `path` (capped at 50 matches/file, 200 total).

        When results are truncated, the final entry is
        `{"truncated": True, "shown": N, "max_matches": 200, "per_file_limit": 50}`.
        """
        return self._rpc.host_call_sync("search.rg", {"query": query, "path": path})
