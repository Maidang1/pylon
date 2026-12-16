from __future__ import annotations

import ast
import asyncio
import inspect
import itertools
import os
import queue
import reprlib
import signal
import sys
import threading
import time
import traceback
import types
from pathlib import Path
from typing import Any

# Support running directly via `python3 python/ptc_worker/runtime.py`
_THIS_DIR = Path(__file__).resolve().parent
_PACKAGE_PARENT = _THIS_DIR.parent
if str(_PACKAGE_PARENT) not in sys.path:
    sys.path.insert(0, str(_PACKAGE_PARENT))

from ptc_worker.rewind import observe_writes
from ptc_worker.rpc import McpToolError, RpcTransport, cell_origin
from ptc_worker.sdk.artifact import ArtifactSDK
from ptc_worker.sdk.browser import BrowserSDK
from ptc_worker.sdk.websearch import WebSearchSDK
from ptc_worker.sdk.display import DisplaySDK
from ptc_worker.sdk.edit import EditSDK
from ptc_worker.sdk.user import UserSDK
from ptc_worker.sdk.fs import FsSDK
from ptc_worker.sdk.mcp import McpSDK
from ptc_worker.sdk.agent_family import AgentMessageSDK, AgentObserveSDK
from ptc_worker.sdk.rlm import RlmSDK
from ptc_worker.sdk.tasks import CompactSDK, GoalSDK, HeartbeatSDK
from ptc_worker.sdk.search import SearchSDK
from ptc_worker.sdk.sh import ShSDK
from ptc_worker.sdk.skills import SkillsSDK
from ptc_worker.skill_modules import SkillModules
from ptc_worker.state import (
    DEFAULT_MAX_BYTES,
    DEFAULT_MAX_VARIABLE_BYTES,
    restore_namespace,
    snapshot_namespace,
)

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

_PREVIEW_ITEMS = 8


def _safe_preview(val: Any, level: int = 2) -> str:
    """repr-like preview that only descends into exact builtin containers.

    reprlib would call repr() (and, for sets and dicts, sort with __lt__) on
    the elements, which runs user code on the RPC reader thread.
    """
    tp = type(val)
    if tp not in _SAFE_REPR_TYPES:
        return f"<{tp.__module__}.{tp.__qualname__} object>"
    if tp is dict:
        if not val:
            return "{}"
        if level <= 0:
            return "{...}"
        parts = [
            f"{_safe_preview(k, level - 1)}: {_safe_preview(v, level - 1)}"
            for k, v in itertools.islice(val.items(), _PREVIEW_ITEMS)
        ]
        more = ", ..." if len(val) > _PREVIEW_ITEMS else ""
        return "{" + ", ".join(parts) + more + "}"
    if tp in (list, tuple, set, frozenset):
        if not val:
            return {list: "[]", tuple: "()", set: "set()", frozenset: "frozenset()"}[tp]
        open_, close = {list: ("[", "]"), tuple: ("(", ")"), set: ("{", "}"), frozenset: ("frozenset({", "})")}[tp]
        if level <= 0:
            return open_ + "..." + close
        parts = [_safe_preview(v, level - 1) for v in itertools.islice(val, _PREVIEW_ITEMS)]
        more = ", ..." if len(val) > _PREVIEW_ITEMS else ""
        trailing = "," if tp is tuple and len(val) == 1 else ""
        return open_ + ", ".join(parts) + trailing + more + close
    # Scalars, str, bytes and range have side-effect-free reprs.
    return _vars_repr.repr(val)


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
        keep = MAX_OVERFLOW_BYTES - self._kept_bytes
        remaining = self._cap_bytes - self._emitted_bytes
        # Each character needs at least one byte. Encoding one extra character
        # lets us detect truncation without copying an arbitrarily large write.
        encoded = data[:max(keep, remaining) + 1].encode("utf-8", errors="replace")
        if keep > 0:
            self._chunks.append(encoded[:keep].decode("utf-8", errors="ignore"))
            self._kept_bytes += min(keep, len(encoded))
        if remaining > 0:
            to_send = encoded[:remaining].decode("utf-8", errors="ignore")
            if to_send:
                self._streamed.append(to_send)
                self._rpc.send({"type": "stream", "id": self._exec_id, "stream": self._stream_name, "chunk": to_send})
            self._emitted_bytes += min(remaining, len(encoded))
        if len(encoded) > remaining and not self.truncated:
            self.truncated = True
            self._rpc.send({
                "type": "stream", "id": self._exec_id, "stream": self._stream_name,
                "chunk": "\n...[output truncated at 16KB; up to 2 MiB per stream saved in _last_overflow_output]...\n",
            })
        return len(data)

    encoding = "utf-8"
    errors = "replace"
    newlines = None

    def writable(self) -> bool:
        return True

    def readable(self) -> bool:
        return False

    def seekable(self) -> bool:
        return False

    @property
    def closed(self) -> bool:
        return False

    def fileno(self) -> int:
        # fd 1 was redirected to the daemon's stderr pipe at startup, never the
        # protocol pipe, so code passing sys.stdout to subprocess stays isolated.
        return 1

    def flush(self) -> None:
        pass

    def close(self) -> None:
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
        # Interrupt bookkeeping shared with the RPC reader thread.
        self._interrupt_lock = threading.Lock()
        self._current_exec_id: str | None = None
        self._interrupt_raised = False
        self._cancelled_exec_ids: dict[str, None] = {}
        self._turn_count = 0
        self._loop = asyncio.new_event_loop()
        self._sh = ShSDK(rpc, self.workspace)
        self._browser = BrowserSDK(rpc)
        self._display = DisplaySDK()
        self._reserved_keys = {
            "browser",
            "display",
            "attach_image",
            "attach_video",
            "user",
            "__builtins__",
            "__name__",
            "__doc__",
            "__package__",
            "fs",
            "edit",
            "search",
            "websearch",
            "artifact",
            "sh",
            "rlm",
            "goal",
            "rlm_heartbeat",
            "compact",
            "agent_observe",
            "agent_message",
            "harness",
            "get_harness_state",
            "skills",
            "mcp",
            "McpToolError",
            "_last_overflow_output",
        }
        rlm = RlmSDK(rpc, shell=self._sh, display=self._display)
        self._bash = rlm.bash
        self._edit = EditSDK(rpc, self.workspace)
        self._skill_modules = SkillModules()
        self.namespace: dict[str, Any] = {
            "__name__": "__ptc__",
            "fs": FsSDK(rpc, self._edit.record_read),
            "edit": self._edit,
            "search": SearchSDK(rpc),
            "websearch": WebSearchSDK(rpc),
            "artifact": ArtifactSDK(rpc),
            "sh": self._sh,
            "browser": self._browser,
            "user": UserSDK(rpc),
            "display": self._display,
            "attach_image": self._display.attach_image,
            "attach_video": self._display.attach_video,
            "rlm": rlm,
            "goal": GoalSDK(rpc),
            "rlm_heartbeat": HeartbeatSDK(rpc),
            "compact": CompactSDK(rpc),
            "agent_observe": AgentObserveSDK(rpc),
            "agent_message": AgentMessageSDK(rpc),
            "harness": rlm.harness,
            "get_harness_state": rlm.get_harness_state,
            "skills": SkillsSDK(rpc),
            "mcp": McpSDK(rpc),
            "McpToolError": McpToolError,
            "_last_overflow_output": "",
        }

    def install_signal_handler(self) -> None:
        """SIGINT from the daemon interrupts the running cell only; idle kernels ignore it."""

        def _on_sigint(signum: int, frame: Any) -> None:
            if self._executing:
                self._interrupt_raised = True
                raise KeyboardInterrupt

        signal.signal(signal.SIGINT, _on_sigint)

    def enqueue_command(self, msg: dict[str, Any]) -> None:
        msg_type = msg.get("type")
        if msg_type == "interrupt":
            self._interrupt_exec(str(msg.get("id", "")))
            return
        if msg_type == "shutdown":
            self._running = False
            self._cmd_queue.put({"type": "shutdown", "id": msg.get("id", "shutdown")})
            return
        if msg_type == "inspect_vars":
            # Served from the reader thread so it works while a cell runs.
            self._send_vars_snapshot(str(msg.get("id", "vars")))
            return
        if msg_type == "bash_activity":
            try:
                reply = self._bash.activity(msg)
            except Exception as exc:
                reply = {"type": "bash_activity_result", "id": msg["id"], "action": msg["action"],
                         "activity_id": msg.get("activityId"), "error": str(exc)}
            self.rpc.send(reply)
            return
        self._cmd_queue.put(msg)

    def _interrupt_exec(self, exec_id: str) -> None:
        """Follows the daemon's SIGINT, which is ignored until a cell executes.

        A cell that has not started yet is marked so it is skipped; a running
        cell whose SIGINT was dropped (sent just before it started) gets one.
        """
        with self._interrupt_lock:
            if self._current_exec_id == exec_id:
                resend = self._executing and not self._interrupt_raised
            else:
                resend = False
                self._cancelled_exec_ids[exec_id] = None
                while len(self._cancelled_exec_ids) > 64:
                    del self._cancelled_exec_ids[next(iter(self._cancelled_exec_ids))]
        if resend:
            signal.raise_signal(signal.SIGINT)

    def inspect_variables(self) -> list[dict[str, str]]:
        """Cheap summary of user variables. Never calls __repr__/__len__ of user-defined types."""
        out: list[dict[str, str]] = []
        for name, val in list(self.namespace.items()):
            if name in self._reserved_keys or name.startswith("_"):
                continue
            tp = type(val)
            if tp is types.ModuleType:
                continue
            # Everything below works on `tp` (never on user-defined
            # `__class__`/`__repr__` lookups): a lazy proxy's property must not
            # run on the RPC reader thread or fail the exec_result.
            if tp in _SAFE_REPR_TYPES:
                try:
                    preview = _safe_preview(val)
                except Exception:
                    preview = f"<{tp.__name__}>"
                if tp in (str, bytes):
                    n = len(val)
                    size = f"{n / 1024:.1f}KB" if n >= 1024 else f"{n}B"
                elif tp in (list, tuple, dict, set, frozenset, range):
                    try:
                        size = f"{len(val)} items"
                    except OverflowError:  # A range can have more than sys.maxsize items.
                        size = f">{sys.maxsize} items"
                else:
                    size = ""
            elif tp in (types.FunctionType, types.BuiltinFunctionType, types.MethodType) or issubclass(tp, type):
                kind = "class" if issubclass(tp, type) else "function"
                try:
                    qualname = getattr(val, "__qualname__", name)
                except Exception:
                    qualname = name
                preview = f"<{kind} {qualname}>"
                size = ""
            else:
                preview = f"<{tp.__module__}.{tp.__qualname__} object>"
                size = ""
            out.append({"name": name, "type": tp.__name__, "size": size, "preview": preview})
        return out

    def _send_vars_snapshot(self, req_id: str) -> None:
        # Always answer: the daemon blocks until this id gets a snapshot.
        try:
            variables = self.inspect_variables()
        except Exception:
            variables = []
        self.rpc.send({"type": "vars_snapshot", "id": req_id, "vars": variables})

    async def _eval_code(self, code: str, stdout_cap: BoundedStreamCapture, origin: tuple[str, int | None]) -> None:
        cell_origin.set(origin)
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

    def execute_turn(self, req_id: str, code: str, tool_span_id: int | None = None, *, native_video: bool = False) -> dict[str, Any]:
        self._display.native_video = native_video
        self._turn_count += 1
        start = time.monotonic()
        stdout_cap = BoundedStreamCapture(self.rpc, "stdout", req_id)
        stderr_cap = BoundedStreamCapture(self.rpc, "stderr", req_id)

        old_stdout, old_stderr = sys.stdout, sys.stderr
        sys.stdout = stdout_cap  # type: ignore[assignment]
        sys.stderr = stderr_cap  # type: ignore[assignment]
        ok = True
        tb_text = ""

        with self._interrupt_lock:
            self._current_exec_id = req_id
            self._interrupt_raised = False
            cancelled_early = self._cancelled_exec_ids.pop(req_id, False) is None

        task = self._loop.create_task(self._eval_code(code, stdout_cap, (req_id, tool_span_id)))
        try:
            try:
                # Set inside the try so a SIGINT right after it is handled below.
                self._executing = True
                if cancelled_early:
                    raise KeyboardInterrupt
                with observe_writes(self.workspace, self.rpc.send, self._edit.record_read):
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
            with self._interrupt_lock:
                self._current_exec_id = None
            sys.stdout = old_stdout
            sys.stderr = old_stderr

        # The traceback is returned only as `error` (the TUI renders it from
        # exec_end); streaming it as well showed it twice.

        truncated = stdout_cap.truncated or stderr_cap.truncated
        if truncated:
            self.namespace["_last_overflow_output"] = stdout_cap.full_text() + stderr_cap.full_text()

        try:
            variables = self.inspect_variables()
        except Exception:
            variables = []
        return {
            "type": "exec_result",
            **self._display.drain(),
            "id": req_id,
            "turn": self._turn_count,
            "ok": ok,
            "duration_ms": int((time.monotonic() - start) * 1000),
            "truncated": truncated,
            "stdout": stdout_cap.streamed_text(),
            "stderr": stderr_cap.streamed_text(),
            "error": tb_text,
            "vars": variables,
        }

    def snapshot_state(self, msg: dict[str, Any]) -> dict[str, Any]:
        """Serializes user variables to the daemon-chosen paths (§6.2)."""
        res = snapshot_namespace(
            self.namespace,
            self._reserved_keys,
            str(msg.get("path", "")),
            str(msg.get("manifest_path", "")),
            int(msg.get("max_bytes", DEFAULT_MAX_BYTES)),
            int(msg.get("max_variable_bytes", DEFAULT_MAX_VARIABLE_BYTES)),
        )
        return {"type": "snapshot_result", "id": msg.get("id", ""), **res}

    def restore_state(self, msg: dict[str, Any]) -> dict[str, Any]:
        """Loads a snapshot into the namespace before any user code runs (revive)."""
        res = restore_namespace(
            self.namespace,
            str(msg.get("path", "")),
            msg.get("manifest_path"),
            int(msg.get("max_bytes", DEFAULT_MAX_BYTES)),
            int(msg.get("max_variable_bytes", DEFAULT_MAX_VARIABLE_BYTES)),
        )
        return {"type": "restore_result", "id": msg.get("id", ""), **res}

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
                    res = self.execute_turn(req_id, str(msg.get("code", "")), msg.get("tool_span_id"),
                                            native_video=msg.get("native_video") is True)
                    self.rpc.send(res)
                elif msg_type == "snapshot_state":
                    # Runs on the command thread, so it is ordered with execs.
                    self.rpc.send(self.snapshot_state(msg))
                elif msg_type == "restore_state":
                    self.rpc.send(self.restore_state(msg))
                elif msg_type == "load_skills":
                    rows = self._skill_modules.load(msg["packages"], self.namespace, self._reserved_keys)
                    self.rpc.send({"type": "skills_result", "id": req_id, "skills": rows})
        finally:
            try:
                self._browser.close()
            finally:
                self._sh.close()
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
    # The daemon only sends valid UTF-8, but a decode error here would kill
    # the RPC reader thread and wedge the kernel, so never raise on input.
    proto_in = os.fdopen(os.dup(0), "r", encoding="utf-8", errors="replace")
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
    from ptc_worker.sdk.host_bridge import install_kernel_module
    install_kernel_module(runtime.namespace["rlm"])
    runtime.install_signal_handler()
    runtime.run_forever()


if __name__ == "__main__":
    main()
