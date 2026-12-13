from __future__ import annotations

from typing import Any


class HarnessSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def read_memory(self) -> str:
        return self._rpc.host_call_sync("harness.read_memory", {})

    def search_memories(
        self, query: str, *, limit: int = 5
    ) -> list[dict[str, Any]]:
        """Search enabled scopes. Each hit has scope, entry, score and stale.

        entry contains id, text, source, ts_ms and revision. Verify hints against
        current files, especially when stale or the revision is unknown.
        """
        return self._rpc.host_call_sync(
            "harness.search_memories", {"query": query, "limit": limit}
        )

    def instructions_for(self, directory: str) -> str:
        """Additional instructions from workspace descendants, outermost first."""
        return self._rpc.host_call_sync("harness.instructions_for", {"directory": directory})

    def search_history(
        self, query: str, *, role: str | None = None, limit: int = 10
    ) -> list[dict[str, Any]]:
        """Search active-branch conversation history (including pre-compaction turns)."""
        return self._rpc.host_call_sync(
            "harness.search_history", {"query": query, "role": role, "limit": limit}
        )
