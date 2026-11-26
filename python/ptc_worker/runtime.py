from __future__ import annotations

import ast
import asyncio
import inspect
import os
import queue
import reprlib
import signal
import sys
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

# Output streamed live and returned to the model, per stream and per cell.
MAX_STREAM_BYTES = 16 * 1024
# Output kept for `_last_overflow_output` beyond the streamed part.
MAX_OVERFLOW_BYTES = 2 * 1024 * 1024

_TOP_LEVEL_AWAIT = ast.PyCF_ALLOW_TOP_LEVEL_AWAIT

# Builtin types whose repr is cheap and side-effect free (safe for /vars).
_SAFE_REPR_TYPES = (int, float, complex, bool, str, bytes, type(None), list, tuple, dict, set, frozenset, range)

_vars_repr = reprlib.Repr()
_vars_repr.maxstring = 100
_vars_repr.maxother = 100
_vars_repr.maxlist = _vars_repr.maxtuple = _vars_repr.maxset = _vars_repr.maxdict = 8
_vars_repr.maxlevel = 2

_value_repr = reprlib.Repr()
_value_repr.maxstring = 4000
_value_repr.maxother = 4000
_value_repr.maxlist = _value_repr.maxtuple = _value_repr.maxset = _value_repr.maxdict = 100


class BoundedStreamCapture:
    """Streams the first MAX_STREAM_BYTES of a cell's output and keeps a bounded overflow."""

    def __init__(self, rpc: RpcTransport, stream_name: str, exec_id: str, cap_bytes: int = MAX_STREAM_BYTES) -> None:
        self._rpc = rpc
        self._stream_name = stream_name
        self._exec_id = exec_id
        self._cap_bytes = cap_bytes
        self._emitted_bytes = 0
        self._streamed: list[str] = []
        self._chunks: list[str] = []
        self._kept_bytes = 0
        self.truncated = False

    def write(self, data: str) -> int:
        if not data:
            return 0
        encoded = data.encode("utf-8", errors="replace")
        if self._kept_bytes < MAX_OVERFLOW_BYTES:
            self._chunks.append(data)
            self._kept_bytes += len(encoded)
        remaining = self._cap_bytes - self._emitted_bytes
        if remaining > 0:
            to_send = encoded[:remaining].decode("utf-8", errors="ignore")
            if to_send:
                self._streamed.append(to_send)
                self._rpc.send({"type": "stream", "id": self._exec_id, "stream": self._stream_name, "chunk": to_send})
            self._emitted_bytes += len(encoded)
            if self._emitted_bytes > self._cap_bytes and not self.truncated:
                self.truncated = True
                self._rpc.send(
                    {
                        "type": "stream",
                        "id": self._exec_id,
                        "stream": self._stream_name,
                        "chunk": "\n...[output truncated at 16KB; full text saved in _last_overflow_output]...\n",
                    }
                )
        else:
            self.truncated = True
        return len(data)

    def flush(self) -> None:
        pass

    def isatty(self) -> bool:
        return False

    def streamed_text(self) -> str:
        return "".join(self._streamed)

    def full_text(self) -> str:
        return "".join(self._chunks)


class PtcRuntime:
    """Persistent Python 3.12 async REPL runtime."""

    def __init__(self, rpc: RpcTransport, workspace: str | None = None) -> None:
        self.rpc = rpc
        self.workspace = workspace or os.getcwd()
        self._cmd_queue: queue.Queue[dict[str, Any]] = queue.Queue()
        self._running = True
        self._executing = False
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

    def install_signal_handler(self) -> None:
        """SIGINT from the daemon interrupts the running cell only; idle kernels ignore it."""

        def _on_sigint(signum: int, frame: Any) -> None:
            if self._executing:
                raise KeyboardInterrupt

        signal.signal(signal.SIGINT, _on_sigint)

    def enqueue_command(self, msg: dict[str, Any]) -> None:
        msg_type = msg.get("type")
        if msg_type == "interrupt":
            # Legacy path; the daemon now sends SIGINT.
            if self._executing:
                signal.raise_signal(signal.SIGINT)
            return
        if msg_type == "shutdown":
            self._running = False
            self._cmd_queue.put({"type": "shutdown", "id": msg.get("id", "shutdown")})
            return
        if msg_type == "inspect_vars":
            # Served from the reader thread so it works while a cell runs.
            self._send_vars_snapshot(str(msg.get("id", "vars")))
            return
        self._cmd_queue.put(msg)

    def inspect_variables(self) -> list[dict[str, str]]:
        """Cheap summary of user variables. Never calls __repr__/__len__ of user-defined types."""
        out: list[dict[str, str]] = []
        for name, val in list(self.namespace.items()):
            if name in self._reserved_keys or name.startswith("_"):
                continue
            if inspect.ismodule(val):
                continue
            tp = type(val)
            if isinstance(val, _SAFE_REPR_TYPES) and tp in _SAFE_REPR_TYPES:
                try:
                    preview = _vars_repr.repr(val)
                except Exception:
                    preview = f"<{tp.__name__}>"
                if isinstance(val, (str, bytes)):
                    n = len(val)
                    size = f"{n / 1024:.1f}KB" if n >= 1024 else f"{n}B"
                elif isinstance(val, (list, tuple, dict, set, frozenset, range)):
                    size = f"{len(val)} items"
                else:
                    size = ""
            elif inspect.isfunction(val) or inspect.isclass(val):
                preview = f"<{'class' if inspect.isclass(val) else 'function'} {getattr(val, '__qualname__', name)}>"
                size = ""
            else:
                preview = f"<{tp.__module__}.{tp.__qualname__} object>"
                size = ""
            out.append({"name": name, "type": tp.__name__, "size": size, "preview": preview})
        return out

    def _send_vars_snapshot(self, req_id: str) -> None:
        self.rpc.send({"type": "vars_snapshot", "id": req_id, "vars": self.inspect_variables()})

    async def _eval_code(self, code: str, stdout_cap: BoundedStreamCapture) -> None:
        tree = ast.parse(code, "<ptc>", "exec")
        last_expr = None
        if tree.body and isinstance(tree.body[-1], ast.Expr):
            last_expr = tree.body.pop()
        if tree.body:
            compiled = compile(tree, "<ptc>", "exec", flags=_TOP_LEVEL_AWAIT)
            result = eval(compiled, self.namespace, self.namespace)
            if compiled.co_flags & inspect.CO_COROUTINE:
                await result
        if last_expr is not None:
            expr = ast.Expression(last_expr.value)
            ast.copy_location(expr, last_expr)
            compiled = compile(expr, "<ptc>", "eval", flags=_TOP_LEVEL_AWAIT)
            value = eval(compiled, self.namespace, self.namespace)
            if compiled.co_flags & inspect.CO_COROUTINE:
                value = await value
            if value is not None:
                # REPL echo: shown in the cell and returned to the model.
                self.namespace["_"] = value
                stdout_cap.write(_value_repr.repr(value) + "\n")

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

        task = self._loop.create_task(self._eval_code(code, stdout_cap))
        self._executing = True
        try:
            try:
                self._loop.run_until_complete(task)
            except KeyboardInterrupt:
                # Raised either inside the user's code (task already finished)
                # or while the loop was waiting (task still pending).
                self._executing = False
                if not task.done():
                    task.cancel()
                    try:
                        self._loop.run_until_complete(task)
                    except BaseException:
                        pass
                elif not task.cancelled():
                    task.exception()  # mark retrieved: avoids a "never retrieved" log
                raise
        except (KeyboardInterrupt, asyncio.CancelledError):
            ok = False
            tb_text = "KeyboardInterrupt: execution interrupted by user"
        except BaseException:
            ok = False
            etype, evalue, etb = sys.exc_info()
            tb_text = "".join(traceback.format_exception(etype, evalue, _user_frames(etb)))
        finally:
            self._executing = False
            sys.stdout = old_stdout
            sys.stderr = old_stderr

        if tb_text:
            # Show the traceback in the cell; it is returned separately as `error`.
            self.rpc.send({"type": "stream", "id": req_id, "stream": "stderr", "chunk": tb_text})

        truncated = stdout_cap.truncated or stderr_cap.truncated
        if truncated:
            self.namespace["_last_overflow_output"] = stdout_cap.full_text() + stderr_cap.full_text()

        return {
            "type": "exec_result",
            "id": req_id,
            "turn": self._turn_count,
            "ok": ok,
            "duration_ms": int((time.monotonic() - start) * 1000),
            "truncated": truncated,
            "stdout": stdout_cap.streamed_text(),
            "stderr": stderr_cap.streamed_text(),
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
                except KeyboardInterrupt:
                    continue
                msg_type = msg.get("type")
                req_id = str(msg.get("id", ""))
                if msg_type == "shutdown":
                    break
                if msg_type == "exec":
                    res = self.execute_turn(req_id, str(msg.get("code", "")))
                    self.rpc.send(res)
        finally:
            self.rpc.close()
            self._loop.close()


def _user_frames(tb: Any) -> Any:
    """Drops runtime-internal frames so tracebacks start at the user's cell."""
    cur = tb
    while cur is not None and cur.tb_frame.f_code.co_filename != "<ptc>":
        cur = cur.tb_next
    return cur or tb


def _isolate_protocol_fds() -> tuple[Any, Any]:
    """Moves the protocol pipes off fd 0/1.

    User code and its subprocesses must never read protocol frames from fd 0
    or corrupt them by writing to fd 1, so fd 0 becomes /dev/null and fd 1 is
    redirected to fd 2 (captured by the daemon and shown in the cell).
    """
    proto_in = os.fdopen(os.dup(0), "r", encoding="utf-8")
    proto_out = os.fdopen(os.dup(1), "w", encoding="utf-8")
    devnull = os.open(os.devnull, os.O_RDONLY)
    os.dup2(devnull, 0)
    os.close(devnull)
    os.dup2(2, 1)
    sys.stdin = open(os.devnull, "r", encoding="utf-8")
    sys.stdout = os.fdopen(os.dup(1), "w", encoding="utf-8", buffering=1)
    return proto_in, proto_out


def main() -> None:
    proto_in, proto_out = _isolate_protocol_fds()
    rpc = RpcTransport(proto_in=proto_in, proto_out=proto_out)
    runtime = PtcRuntime(rpc=rpc)
    runtime.install_signal_handler()
    runtime.run_forever()


if __name__ == "__main__":
    main()
