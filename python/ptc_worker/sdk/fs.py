from __future__ import annotations

from typing import Any, Callable


class FsSDK:
    def __init__(self, rpc: Any, record_read: Callable[[str], None] | None = None) -> None:
        self._rpc = rpc
        self._record_read = record_read

    def read(self, path: str, start_line: int | None = None, end_line: int | None = None) -> str:
        text = self._rpc.host_call_sync(
            "fs.read", {"path": path, "start_line": start_line, "end_line": end_line}
        )
        if self._record_read is not None:
            self._record_read(path)
        return text

    def write(self, path: str, content: str) -> dict[str, Any]:
        return self._rpc.host_call_sync("fs.write", {"path": path, "content": content})

    def list(self, path: str = ".") -> list[str]:
        return self._rpc.host_call_sync("fs.list", {"path": path})

    def exists(self, path: str) -> bool:
        return bool(self._rpc.host_call_sync("fs.exists", {"path": path}))
