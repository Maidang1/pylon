from __future__ import annotations

import os
import time
from pathlib import Path
from typing import Any

from .terminal import Terminal


class ShSDK:
    def __init__(self, rpc: Any, workspace: str | None = None) -> None:
        self._rpc = rpc
        self._workspace = Path(workspace or os.getcwd()).resolve()
        self._terminals: set[Terminal] = set()

    async def start(self, cmd: str, cwd: str | None = None, tty: bool = True) -> Terminal:
        """Start a kernel-local interactive shell command after host approval."""
        approved = await self._rpc.host_call_async("sh.start", {"cmd": cmd, "cwd": cwd, "tty": tty})
        if approved is not True:
            raise PermissionError("sh.start was not approved")
        # Match the host's resolvePath order (normalize '..' before symlinks).
        directory = Path(os.path.normpath(self._workspace / (cwd or "."))).resolve(strict=True)
        if not directory.is_relative_to(self._workspace):
            raise PermissionError("sh.start requires a cwd inside the workspace")
        proc = Terminal(cmd, directory, tty)
        self._terminals.add(proc)
        proc._start_reader(self._terminals.discard)
        return proc

    def close(self) -> None:
        """Stop all interactive groups concurrently within the kernel shutdown grace."""
        terminals = self._terminals.copy()
        for proc in terminals:
            proc._stop.set()
        deadline = time.monotonic() + 1.5
        for proc in terminals:
            proc._reader.join(max(0, deadline - time.monotonic()))

    def run(
        self,
        cmd: str,
        cwd: str | None = None,
        timeout: int = 120,
        escalate: bool = False,
        justification: str | None = None,
    ) -> dict[str, Any]:
        """Run a shell command (killed with its process group after `timeout` seconds).

        Commands run inside the sandbox when the mode has one; `escalate=True`
        asks the user to run this one command outside it (explain why in
        `justification`).
        """
        return self._rpc.host_call_sync(
            "sh.run",
            {"cmd": cmd, "cwd": cwd, "timeout": timeout, "escalate": escalate, "justification": justification},
        )

    def bg(
        self,
        cmd: str,
        cwd: str | None = None,
        name: str | None = None,
        escalate: bool = False,
        justification: str | None = None,
    ) -> dict[str, Any]:
        """Start a background command; output goes to a log file (see bg_status)."""
        return self._rpc.host_call_sync(
            "sh.bg",
            {"cmd": cmd, "cwd": cwd, "name": name, "escalate": escalate, "justification": justification},
        )

    def bg_status(self, task_id: str) -> dict[str, Any]:
        return self._rpc.host_call_sync("sh.bg_status", {"id": task_id})
