from __future__ import annotations

import os
from typing import Any


class EditSDK:
    def __init__(self, rpc: Any, workspace: str | None = None) -> None:
        self._rpc = rpc
        self._workspace = os.path.realpath(workspace or os.getcwd())
        self._reads: dict[str, tuple[int, int]] = {}

    def _canonical(self, path: str) -> str:
        return os.path.realpath(os.path.join(self._workspace, path))

    @staticmethod
    def _stamp(path: str) -> tuple[int, int]:
        info = os.stat(path)
        return info.st_mtime_ns, info.st_size

    def record_read(self, path: str) -> None:
        """Remember the file version seen in this live kernel."""
        try:
            resolved = self._canonical(path)
            self._reads[resolved] = self._stamp(resolved)
        except OSError:
            # The host may have authorized a read beyond the kernel sandbox.
            return

    async def __call__(self, path: str, old_str: str, new_str: str) -> str:
        """Replace exactly one occurrence in an existing file read by this kernel."""
        path = os.fspath(path)
        if not isinstance(path, str) or not isinstance(old_str, str) or not isinstance(new_str, str):
            raise TypeError("edit requires a path and two text strings")
        if not old_str:
            raise ValueError("old_str must not be empty")
        resolved = self._canonical(path)
        current = self._stamp(resolved)
        seen = self._reads.get(resolved)
        if seen is None:
            raise RuntimeError(f"Read {path} before editing it with fs.read or open")
        if seen != current:
            raise RuntimeError(f"{path} changed on disk since the last read. Read it again before editing.")
        await self._rpc.host_call_async(
            "edit.replace", {"path": path, "old": old_str, "new": new_str, "replace_all": False}
        )
        self.record_read(path)
        return f"Edited {path}."

    def replace(self, path: str, old: str, new: str, replace_all: bool = False) -> dict[str, Any]:
        """Replace `old` with `new`. `old` must match exactly once unless replace_all=True."""
        return self._rpc.host_call_sync(
            "edit.replace", {"path": path, "old": old, "new": new, "replace_all": replace_all}
        )

    def create(self, path: str, content: str) -> dict[str, Any]:
        return self._rpc.host_call_sync("edit.create", {"path": path, "content": content})
