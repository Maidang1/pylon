from __future__ import annotations

import asyncio
import concurrent.futures
import json
import sys
import threading
import uuid
from contextvars import ContextVar
from typing import Any, Callable, Optional

# Sync host calls wake up this often so a pending KeyboardInterrupt (from the
# daemon's SIGINT) is delivered promptly even on platforms where lock waits are
# not interrupted by signals.
_WAIT_SLICE_S = 0.2

# Each asyncio task inherits the execution that created it, even if it resumes
# while a later cell is running. Calls outside a cell have no recorded origin.
cell_origin: ContextVar[tuple[str, int | None] | None] = ContextVar("cell_origin", default=None)


class HostCallError(RuntimeError):
    """Raised when a host-bridged SDK call fails or is rejected by user policy."""


class McpToolError(HostCallError):
    """Raised when an MCP tool call fails (execution/protocol/result error)."""


class RpcTransport:
    """Thread-safe NDJSON transport over the protocol pipes."""

    def __init__(
        self,
        proto_in=None,
        proto_out=None,
    ) -> None:
        self._in = proto_in or sys.stdin
        self._out = proto_out or sys.stdout
        self._write_lock = threading.Lock()
        self._pending_lock = threading.Lock()
        self._pending: dict[str, concurrent.futures.Future[Any]] = {}
        self._on_command: Optional[Callable[[dict[str, Any]], None]] = None
        self._reader_thread: Optional[threading.Thread] = None
        self._closed = False

    def start_reader(self, on_command: Callable[[dict[str, Any]], None]) -> None:
        self._on_command = on_command
        if self._reader_thread is not None:
            return
        self._reader_thread = threading.Thread(
            target=self._read_loop, name="ptc-rpc-reader", daemon=True
        )
        self._reader_thread.start()

    def _read_loop(self) -> None:
        while not self._closed:
            try:
                line = self._in.readline()
            except (OSError, ValueError):
                # Unreadable pipe: behave like EOF instead of silently killing
                # the only thread that delivers host results.
                line = ""
            if not line:
                self._fail_all_pending("RPC stdin closed")
                if self._on_command:
                    self._on_command({"type": "shutdown", "id": "eof"})
                break
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError as exc:
                self.send({"type": "error", "message": f"Invalid JSON frame: {exc}"})
                continue

            msg_type = msg.get("type")
            if msg_type == "host_result":
                req_id = str(msg.get("id", ""))
                with self._pending_lock:
                    fut = self._pending.pop(req_id, None)
                if fut is not None and not fut.done():
                    if msg.get("ok", False):
                        fut.set_result(msg.get("result"))
                    else:
                        err_msg = str(msg.get("error", "Host call failed"))
                        if msg.get("error_type") == "McpToolError":
                            fut.set_exception(McpToolError(err_msg))
                        else:
                            fut.set_exception(HostCallError(err_msg))
            elif self._on_command is not None:
                try:
                    self._on_command(msg)
                except Exception as exc:
                    self.send({"type": "error", "message": f"Failed to handle {msg_type!r} frame: {exc}"})

    def _fail_all_pending(self, reason: str) -> None:
        with self._pending_lock:
            pending = list(self._pending.values())
            self._pending.clear()
        for fut in pending:
            if not fut.done():
                fut.set_exception(HostCallError(reason))

    def send(self, payload: dict[str, Any]) -> None:
        self._send_encoded(json.dumps(payload, ensure_ascii=False))

    def _send_encoded(self, encoded: str) -> None:
        with self._write_lock:
            self._out.write(encoded + "\n")
            self._out.flush()

    def submit_host_call(self, tool: str, args: dict[str, Any]) -> tuple[str, concurrent.futures.Future[Any]]:
        req_id = f"hc_{uuid.uuid4().hex[:12]}"
        frame: dict[str, Any] = {"type": "host_call", "id": req_id, "tool": tool, "args": args}
        if (origin := cell_origin.get()) is not None:
            exec_id, tool_span_id = origin
            frame["exec_id"] = exec_id
            if tool_span_id is not None:
                frame["tool_span_id"] = tool_span_id
        # Reject non-JSON arguments before creating a request the host cannot decode.
        encoded = json.dumps(frame, ensure_ascii=False, allow_nan=False)
        fut: concurrent.futures.Future[Any] = concurrent.futures.Future()
        with self._pending_lock:
            self._pending[req_id] = fut
        try:
            self._send_encoded(encoded)
        except BaseException:
            with self._pending_lock:
                self._pending.pop(req_id, None)
            raise
        return req_id, fut

    def cancel_host_call(self, req_id: str) -> None:
        """Abandons a pending call and asks the host to stop it (kills its process group)."""
        with self._pending_lock:
            pending = self._pending.pop(req_id, None)
        if pending is None:
            return
        pending.cancel()
        try:
            self.send({"type": "host_cancel", "id": req_id})
        except Exception:
            pass

    def host_call_sync(self, tool: str, args: dict[str, Any], timeout: Optional[float] = None) -> Any:
        req_id, fut = self.submit_host_call(tool, args)
        waited = 0.0
        try:
            while True:
                try:
                    return fut.result(timeout=_WAIT_SLICE_S)
                except concurrent.futures.TimeoutError:
                    waited += _WAIT_SLICE_S
                    if timeout is not None and waited >= timeout:
                        raise HostCallError(f"{tool} timed out after {timeout}s") from None
        except BaseException:
            # KeyboardInterrupt (user interrupt) or timeout: stop the host side too.
            if not fut.done():
                self.cancel_host_call(req_id)
            raise

    async def host_call_async(self, tool: str, args: dict[str, Any]) -> Any:
        req_id, fut = self.submit_host_call(tool, args)
        try:
            return await asyncio.shield(asyncio.wrap_future(fut))
        except asyncio.CancelledError:
            self.cancel_host_call(req_id)
            raise

    def close(self) -> None:
        self._closed = True
        self._fail_all_pending("Transport closed")
