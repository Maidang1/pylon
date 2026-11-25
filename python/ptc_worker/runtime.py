from __future__ import annotations

import ast
import asyncio
import inspect
import os
import queue
import sys
import threading
import time
import traceback
from pathlib import Path
from typing import Any

# Support running directly via `python3 python/ptc_worker/runtime.py`
_THIS_DIR = Path(__file__).resolve().parent
_PACKAGE_PARENT = _THIS_DIR.parent
if str(_PACKAGE_PARENT) not in sys.path:
    sys.path.insert(0, str(_PACKAGE_PARENT))

from ptc_worker.rpc import RpcTransport
from ptc_worker.sdk.edit import EditSDK
from ptc_worker.sdk.fs import FsSDK
from ptc_worker.sdk.harness import HarnessSDK
from ptc_worker.sdk.rlm import RlmSDK
from ptc_worker.sdk.search import SearchSDK
from ptc_worker.sdk.sh import ShSDK

MAX_STREAM_BYTES = 16 * 1024


class BoundedStreamCapture:
    """Captures stdout/stderr chunks, streams within 16KB cap, and saves overflow."""

    def __init__(self, rpc: RpcTransport, stream_name: str, exec_id: str, cap_bytes: int = MAX_STREAM_BYTES) -> None:
        self._rpc = rpc
        self._stream_name = stream_name
        self._exec_id = exec_id
        self._cap_bytes = cap_bytes
        self._emitted_bytes = 0
        self._chunks: list[str] = []
        self.truncated = False

    def write(self, data: str) -> int:
        if not data:
            return 0
        self._chunks.append(data)
        encoded = data.encode("utf-8", errors="replace")
        remaining = self._cap_bytes - self._emitted_bytes
        if remaining > 0:
            to_send = encoded[:remaining].decode("utf-8", errors="ignore")
            if to_send:
                self._rpc.send(
                    {
                        "type": "stream",
                        "id": self._exec_id,
                        "stream": self._stream_name,
                        "chunk": to_send,
                    }
                )
            self._emitted_bytes += len(encoded)
            if self._emitted_bytes > self._cap_bytes and not self.truncated:
                self.truncated = True
                self._rpc.send(
                    {
                        "type": "stream",
                        "id": self._exec_id,
                        "stream": self._stream_name,
                        "chunk": "\n...[stdout/stderr truncated at 16KB; full text saved in _last_overflow_output]...\n",
                    }
                )
        else:
            self.truncated = True
        return len(data)

    def flush(self) -> None:
        pass

    def full_text(self) -> str:
        return "".join(self._chunks)


class PtcRuntime:
    """Persistent Python 3.12 async REPL runtime."""

    def __init__(self, rpc: RpcTransport, workspace: str | None = None) -> None:
        self.rpc = rpc
        self.workspace = workspace or os.getcwd()
        self._cmd_queue: queue.Queue[dict[str, Any]] = queue.Queue()
        self._running = True
        self._turn_count = 0
        self._loop = asyncio.new_event_loop()
        self._reserved_keys = {
            "__builtins__",
            "__name__",
            "__doc__",
            "__package__",
            "fs",
            "edit",
            "search",
            "sh",
            "rlm",
            "harness",
            "_last_overflow_output",
        }
        self.namespace: dict[str, Any] = {
            "__name__": "__ptc__",
            "fs": FsSDK(rpc),
            "edit": EditSDK(rpc),
            "search": SearchSDK(rpc),
            "sh": ShSDK(rpc),
            "rlm": RlmSDK(rpc),
            "harness": HarnessSDK(rpc),
            "_last_overflow_output": "",
        }
        self._active_task: asyncio.Task[Any] | None = None

    def enqueue_command(self, msg: dict[str, Any]) -> None:
        msg_type = msg.get("type")
        if msg_type == "interrupt":
            if self._active_task is not None and not self._active_task.done():
                self._loop.call_soon_threadsafe(self._active_task.cancel)
            return
        if msg_type == "shutdown":
            self._running = False
            self._cmd_queue.put({"type": "shutdown", "id": msg.get("id", "shutdown")})
            return
        if msg_type == "inspect_vars":
            # Fast-path variable inspection even if queue is busy
            self._send_vars_snapshot(str(msg.get("id", "vars")))
            return
        self._cmd_queue.put(msg)

    def _format_size(self, value: Any) -> str:
        try:
            if isinstance(value, (list, dict, tuple, set)):
                return f"{len(value)} items"
            if isinstance(value, (str, bytes)):
                b = len(value)
                return f"{b / 1024:.1f}KB" if b >= 1024 else f"{b}B"
            return f"{sys.getsizeof(value)}B"
        except Exception:
            return "?"

    def inspect_variables(self) -> list[dict[str, str]]:
        out: list[dict[str, str]] = []
        for name, val in list(self.namespace.items()):
            if name in self._reserved_keys or name.startswith("_"):
                continue
            if inspect.ismodule(val):
                continue
            preview = repr(val)
            if len(preview) > 120:
                preview = preview[:117] + "..."
            out.append(
                {
                    "name": name,
                    "type": type(val).__name__,
                    "size": self._format_size(val),
                    "preview": preview,
                }
            )
        return out

    def _send_vars_snapshot(self, req_id: str) -> None:
        self.rpc.send(
            {
                "type": "vars_snapshot",
                "id": req_id,
                "vars": self.inspect_variables(),
            }
        )

    async def _eval_code(self, code: str) -> None:
        flags = ast.PyCF_ALLOW_TOP_LEVEL_AWAIT
        compiled = compile(code, "<ptc>", "exec", flags=flags)
        result = eval(compiled, self.namespace, self.namespace)
        if inspect.isawaitable(result):
            await result

    def execute_turn(self, req_id: str, code: str) -> dict[str, Any]:
        self._turn_count += 1
        start = time.monotonic()
        stdout_cap = BoundedStreamCapture(self.rpc, "stdout", req_id)
        stderr_cap = BoundedStreamCapture(self.rpc, "stderr", req_id)

        old_stdout, old_stderr = sys.stdout, sys.stderr
        sys.stdout = stdout_cap  # type: ignore[assignment]
        sys.stderr = stderr_cap  # type: ignore[assignment]
        ok = True
        tb_text = ""

        async def _runner() -> None:
            self._active_task = asyncio.current_task()
            try:
                await self._eval_code(code)
            finally:
                self._active_task = None

        try:
            self._loop.run_until_complete(_runner())
        except asyncio.CancelledError:
            ok = False
            tb_text = "KeyboardInterrupt: Execution interrupted by user"
            stderr_cap.write(tb_text + "\n")
        except BaseException:
            ok = False
            tb_text = traceback.format_exc()
            stderr_cap.write(tb_text)
        finally:
            sys.stdout = old_stdout
            sys.stderr = old_stderr

        if stdout_cap.truncated or stderr_cap.truncated:
            self.namespace["_last_overflow_output"] = (
                stdout_cap.full_text() + stderr_cap.full_text()
            )

        duration_ms = int((time.monotonic() - start) * 1000)
        return {
            "type": "exec_result",
            "id": req_id,
            "turn": self._turn_count,
            "ok": ok,
            "duration_ms": duration_ms,
            "truncated": stdout_cap.truncated or stderr_cap.truncated,
            "error": tb_text,
            "vars": self.inspect_variables(),
        }

    def run_forever(self) -> None:
        self.rpc.start_reader(self.enqueue_command)
        self.rpc.send({"type": "ready", "pid": os.getpid(), "python": sys.version.split()[0]})
        try:
            while self._running:
                try:
                    msg = self._cmd_queue.get(timeout=0.1)
                except queue.Empty:
                    continue
                msg_type = msg.get("type")
                req_id = str(msg.get("id", ""))
                if msg_type == "shutdown":
                    break
                if msg_type == "exec":
                    code = str(msg.get("code", ""))
                    res = self.execute_turn(req_id, code)
                    self.rpc.send(res)
        finally:
            self.rpc.close()
            self._loop.close()


def main() -> None:
    proto_in = sys.stdin
    proto_out = sys.stdout
    rpc = RpcTransport(proto_in=proto_in, proto_out=proto_out)
    runtime = PtcRuntime(rpc=rpc)
    runtime.run_forever()


if __name__ == "__main__":
    main()
