from __future__ import annotations

from typing import Any


class EditSDK:
    def __init__(self, rpc: Any) -> None:
        self._rpc = rpc

    def replace(self, path: str, old: str, new: str) -> dict[str, Any]:
        return self._rpc.host_call_sync(
            "edit.replace", {"path": path, "old": old, "new": new}
        )

    def create(self, path: str, content: str) -> dict[str, Any]:
        return self._rpc.host_call_sync("edit.create", {"path": path, "content": content})
