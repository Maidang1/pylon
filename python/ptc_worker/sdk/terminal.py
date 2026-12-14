"""Kernel-local POSIX terminals. The REPL event loop sleeps between cells."""

from __future__ import annotations

import asyncio
import codecs
import errno
import math
import os
import select
import signal
import subprocess
import sys
import termios
import threading
import time
from collections.abc import Callable
from contextlib import suppress
from pathlib import Path

_MAX_PENDING = 1024 * 1024
# Acquire a controlling terminal after setsid. Avoid preexec_fn in the
# multithreaded worker, and don't import Python modules from the workspace.
_CTTY = """
import fcntl, os, sys, termios
fcntl.ioctl(0, termios.TIOCSCTTY, 0)
os.execv('/bin/sh', ['sh', '-c', sys.argv[1]])
"""
# A forced kernel stop kills the worker's group. A terminal must have a
# separate group, so an independent pipe reader handles that case even when
# the worker is killed during a cell and cannot run its finally block.
_WATCH = """
import os, signal, sys
if not os.read(0, 1):
    try:
        os.killpg(int(sys.argv[1]), signal.SIGKILL)
    except ProcessLookupError:
        pass
"""


def _deadline(timeout: float) -> float:
    if not math.isfinite(timeout) or timeout < 0:
        raise ValueError("timeout must be finite and nonnegative")
    return time.monotonic() + timeout


class Terminal:
    """One sh.start process group, with a single merged output stream."""

    def __init__(self, cmd: str, cwd: Path, tty: bool, *, shell="/bin/sh", env=None) -> None:
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._pending = ""
        self._lost = 0
        self._error: OSError | subprocess.TimeoutExpired | None = None
        self._closed = False
        self._tty = tty
        if tty:
            master, slave = os.openpty()
            try:
                termios.tcsetwinsize(slave, (24, 80))
                self._child = subprocess.Popen(
                    [sys.executable, "-I", "-S", "-c", _CTTY, cmd], cwd=cwd,
                    stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
                )
            except BaseException:
                os.close(master)
                raise
            finally:
                os.close(slave)
            self._input = self._output = os.fdopen(master, "r+b", buffering=0)
        else:
            self._child = subprocess.Popen(
                [shell, "-c", cmd], cwd=cwd, env=env, stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, bufsize=0, start_new_session=True,
            )
            self._input, self._output = self._child.stdin, self._child.stdout
        try:
            os.set_blocking(self._input.fileno(), False)
            os.set_blocking(self._output.fileno(), False)
            self._watch = subprocess.Popen(
                [sys.executable, "-I", "-S", "-c", _WATCH, str(self.pid)],
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
        except BaseException:
            self._signal(signal.SIGKILL)
            self._child.wait(timeout=0.5)
            self._input.close()
            self._output.close()
            raise

    def __reduce_ex__(self, protocol: int):
        raise TypeError("sh.start terminal belongs to this kernel and cannot be restored")

    @property
    def pid(self) -> int:
        return self._child.pid

    @property
    def returncode(self) -> int | None:
        return self._child.returncode

    @property
    def eof(self) -> bool:
        with self._lock:
            return self._closed and not self._pending and not self._lost

    def _start_reader(self, finished: Callable[[Terminal], None]) -> None:
        self._reader = threading.Thread(target=self._pump, args=(finished,), daemon=True, name="sh.start")
        self._reader.start()

    def _signal(self, sig: int) -> None:
        if self._tty:
            # Interactive shells place the foreground job in its own group.
            with suppress(OSError):
                foreground = os.tcgetpgrp(self._output.fileno())
                if foreground > 0 and foreground != self.pid:
                    os.killpg(foreground, sig)
        with suppress(ProcessLookupError):
            try:
                os.killpg(self.pid, sig)
            except PermissionError:
                # Darwin can report EPERM for a group whose last members
                # are already exiting (including PTY hangup on shell exit).
                if self.returncode is None:
                    raise
                time.sleep(0.01)
                os.killpg(self.pid, sig)

    def _append(self, text: str) -> None:
        with self._lock:
            self._pending += text
            if len(self._pending) > _MAX_PENDING:
                self._lost += len(self._pending) - _MAX_PENDING
                self._pending = self._pending[-_MAX_PENDING:]

    def _pump(self, finished: Callable[[Terminal], None]) -> None:
        # Drain even while the kernel is idle or wait() is the only consumer.
        decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
        fd = self._output.fileno()
        poll = select.poll()
        poll.register(fd, select.POLLIN)
        stopping = None
        ended = False
        try:
            while True:
                if self._child.poll() is not None:
                    if not ended:
                        # Don't let background jobs outlive their owning shell.
                        self._signal(signal.SIGKILL)
                        ended = True
                elif self._stop.is_set():
                    if stopping is None:
                        self._signal(signal.SIGTERM)
                        stopping = time.monotonic() + 0.3
                    elif time.monotonic() >= stopping:
                        self._signal(signal.SIGKILL)
                        # On macOS a second killpg while the group is exiting
                        # can report EPERM. Reap the leader before draining.
                        self._child.wait(timeout=0.5)
                        ended = True

                if not poll.poll(0 if ended else 25):
                    if ended:
                        break
                    continue
                try:
                    data = os.read(fd, 65536)
                except BlockingIOError:
                    continue
                except OSError as exc:
                    if not self._tty or exc.errno != errno.EIO:
                        raise
                    data = b""  # Linux PTY with no remaining slave.
                if data:
                    self._append(decoder.decode(data))
                else:
                    poll.unregister(fd)
                    if ended:
                        break
        except (OSError, subprocess.TimeoutExpired) as exc:
            self._error = exc
            if self.returncode is None:
                self._child.kill()
                self._child.wait(timeout=0.5)
        finally:
            self._append(decoder.decode(b"", final=True))
            with self._lock:
                self._input.close()
                self._output.close()
                self._closed = True
            # Normal exit disarms the pipe watcher before closing it.
            self._watch.communicate(input=b".", timeout=1)
            finished(self)

    async def read(self, timeout: float = 1.0, max_chars: int = 16384) -> str:
        """Consume available text, returning '' on timeout or drained EOF."""
        if max_chars < 1:
            raise ValueError("max_chars must be positive")
        deadline = _deadline(timeout)
        while True:
            with self._lock:
                if self._lost:
                    self._pending = f"[sh.start: dropped {self._lost} unread characters]\n" + self._pending
                    self._lost = 0
                if self._pending:
                    chunk, self._pending = self._pending[:max_chars], self._pending[max_chars:]
                    return chunk
                if self._error:
                    raise self._error
                if self._closed or time.monotonic() >= deadline:
                    return ""
            await asyncio.sleep(0.01)

    async def write(self, data: str | bytes, timeout: float = 5.0) -> int:
        """Write text (UTF-8) or bytes as-is. Return the byte count."""
        deadline = _deadline(timeout)
        buf = memoryview(data.encode() if isinstance(data, str) else data)
        sent = 0
        while sent < len(buf):
            with self._lock:
                if self._closed or self.returncode is not None:
                    raise BrokenPipeError("terminal has exited")
                try:
                    sent += os.write(self._input.fileno(), buf[sent:])
                except BlockingIOError:
                    pass
            if sent < len(buf):
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"terminal write timed out after {sent} bytes")
                await asyncio.sleep(0.01)
        return sent

    async def wait(self, timeout: float = 30.0) -> int:
        """Wait for exit and output collection. A timeout leaves the command running."""
        deadline = _deadline(timeout)
        while not self._closed:
            if time.monotonic() >= deadline:
                raise TimeoutError("terminal is still running")
            await asyncio.sleep(0.01)
        if self._error:
            raise self._error
        return self._child.returncode

    async def terminate(self) -> int:
        """Stop the command group (TERM, then KILL), preserving remaining output."""
        self._stop.set()
        return await self.wait(timeout=1.5)
