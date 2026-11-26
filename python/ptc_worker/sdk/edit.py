from __future__ import annotations

from typing import Any


class EditSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def replace(self, path: str, old: str, new: str, replace_all: bool = False) -> dict[str, Any]:
        """Replace `old` with `new`. `old` must match exactly once unless replace_all=True."""
        return self._rpc.host_call_sync(
            "edit.replace", {"path": path, "old": old, "new": new, "replace_all": replace_all}
        )

    def create(self, path: str, content: str) -> dict[str, Any]:
        return self._rpc.host_call_sync("edit.create", {"path": path, "content": content})
