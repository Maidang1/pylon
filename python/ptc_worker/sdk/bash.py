"""Awaitable, kernel-local Bash jobs with optional session-owned persistence."""

from __future__ import annotations

import asyncio
import json
import math
import os
import signal
import sys
import threading
import time
from collections import deque
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from uuid import uuid4

from .bash_process import BashTerminal, PersistentProcess
from .sh import ShSDK

_ACTIVITY_CAP = 16 * 1024


def _wire_size(value):
    return len(json.dumps(value, ensure_ascii=False).encode())


@dataclass(frozen=True)
class BashResult:
    exit_code: int
    output: str
    duration: float

    @property
    def running(self):
        return False


@dataclass(frozen=True)
class BashSnapshot:
    output: str
    duration: float
    result_time: datetime
    handle: BashHandle

    @property
    def running(self):
        return self.handle.running

    @property
    def exit_code(self):
        result = self.poll()
        return None if result is None else result.exit_code

    def poll(self):
        return self.handle.poll()

    def tail(self, n=50):
        return self.handle.tail(n)

    def kill(self, sig=signal.SIGTERM, grace=5.0):
        self.handle.kill(sig, grace)

    def __await__(self):
        return self.handle.__await__()

    @property
    def directive(self):
        return "Still running in the background. Collect the final result after the bash-done notice."

    def __repr__(self):
        return f"BashSnapshot(output={self.output!r}, duration={self.duration:.3f}, handle={self.handle!r}) {self.directive}"


def yield_seconds(concurrency):
    for key in ("PYLON_BASH_AWAIT_TIMEOUT_MS", "PRIME_AGENT_BASH_AWAIT_TIMEOUT_MS"):
        try:
            ms = float(os.environ.get(key, "0"))
        except ValueError:
            continue
        if ms > 0 and math.isfinite(ms):
            return ms / 1000
    for threshold, seconds in ((16, 1), (12, 2), (6, 4), (3, 10)):
        if concurrency >= threshold:
            return seconds
    return 30


class BashHandle:
    def __init__(self, runner, job_id, command, process, context):
        self.command = command
        self._runner, self._id, self._process = runner, job_id, process
        self._started = time.monotonic()
        self.persistent = isinstance(process, PersistentProcess)
        self._activity_id = uuid4().hex
        started_at = process.record["started"] if self.persistent else time.time()
        self._started_at = datetime.fromtimestamp(started_at, timezone.utc).isoformat()
        if self.persistent:
            self._started -= max(0, time.time() - process.record["started"])
        self._released = self.persistent
        self._done = threading.Event()
        self._reaped = threading.Event()
        self._lock = threading.Lock()
        self._result, self._error = None, None
        self._notify = context["notify"]
        self._subagents = context.get("active_subagents", 0)
        self._consumed = self._announcing = self._sent = self._stopped = False
        self._waiters = 0
        try:
            task = asyncio.current_task()
        except RuntimeError:
            task = None
        self._cell_done = task is None
        if task:
            task.add_done_callback(self._end_cell)
        with runner._activity_lock:
            runner._handles[self._activity_id] = self
        process.start(runner.shell._terminals, self._finish)

    def __reduce_ex__(self, protocol):
        raise TypeError("Bash handles belong to a live kernel. Recover saved jobs with rlm.persistent_shells()")

    def __repr__(self):
        state = f"exit_code={self._result.exit_code}" if self._result else "error" if self._error else "running"
        kind = "persistent " if self.persistent else ""
        return f"<BashHandle {kind}pid={self._process.pid} {state} command={self.command!r}>"

    @property
    def pid(self):
        self._released = True
        return self._process.pid

    @property
    def running(self):
        self._released = True
        return not self._reaped.is_set()

    def _finish(self, code, error, *, foreground=False):
        if not self._done.is_set():
            self._error = error
            if error is None:
                self._result = BashResult(code, self._process.output(), time.monotonic() - self._started)
            self._done.set()
        if not foreground:
            self._runner._finished(self)
        self._announce_if_ready()

    def _end_cell(self, task):
        self._cell_done = True
        self._announce_if_ready()

    def _announce_if_ready(self):
        # The REPL event loop stops between cells. Both the terminal reader
        # and the creating cell can be the last party to reach this boundary.
        with self._lock:
            if (not self._notify or not self._cell_done or self._result is None or self._waiters
                    or self._consumed or self._announcing):
                return
            self._announcing = True
        threading.Thread(target=self._announce, daemon=True, name="bash-notice").start()

    def _announce(self):
        try:
            self._runner.rpc.host_call_sync("rlm.bash.completed", {
                "id": self._id, "pid": self._process.pid, "command": self.command[:1000],
                "exit_code": self._result.exit_code, "output_tail": self._result.output[-400:],
                "stopped": self._stopped,
            })
            with self._lock:
                self._sent = True
                consumed = self._consumed
            if consumed:
                self._withdraw()
            if self.persistent:
                self._process.retire()
        except (RuntimeError, OSError) as exc:
            print(f"Bash completion for {self._process.pid} could not be delivered: {exc}", file=sys.stderr)

    def _withdraw(self):
        self._runner.rpc.host_call_sync("rlm.bash.consumed", {"id": self._id})

    def _read_result(self):
        if not self._done.is_set():
            return None
        if self._error:
            raise self._error
        with self._lock:
            if self._consumed:
                return self._result
            self._consumed = True
            sent = self._sent
        if sent:
            self._withdraw()
        if self.persistent:
            self._process.retire()
        return self._result

    def poll(self):
        """Consume the final result, or return None while the process is running."""
        self._released = True
        return self._read_result()

    def output(self):
        self.poll()
        return self._process.output()

    def tail(self, n=50):
        return "\n".join(self.output().splitlines()[-n:])

    def kill(self, sig=signal.SIGTERM, grace=5.0):
        self._released = True
        if not math.isfinite(grace) or grace < 0:
            raise ValueError("grace must be a finite nonnegative number of seconds")
        if self._reaped.is_set():
            return
        self._process.send(sig)
        if sig in (signal.SIGTERM, signal.SIGKILL, signal.SIGINT, signal.SIGHUP, signal.SIGQUIT):
            self._stopped = True
            if sig != signal.SIGKILL:
                def escalate():
                    if not self._reaped.wait(grace):
                        self._process.send(signal.SIGKILL)
                threading.Thread(target=escalate, daemon=True, name="bash-stop").start()

    async def _wait(self):
        owns_command = not self._released
        self._released = True
        with self._lock:
            self._waiters += 1
        try:
            deadline = time.monotonic() + yield_seconds(max(0, self._runner.live_count() - 1) + self._subagents)
            while not self._done.is_set():
                remaining = deadline - time.monotonic()
                if self._notify and remaining <= 0:
                    return BashSnapshot(self._process.output(), time.monotonic() - self._started,
                                        datetime.now(timezone.utc), self)
                await asyncio.sleep(min(0.025, remaining) if self._notify else 0.025)
            return self._read_result()
        except (asyncio.CancelledError, KeyboardInterrupt):
            if owns_command:
                self.kill(grace=0.5)
                await asyncio.to_thread(self._done.wait, 2.5)
                self._read_result()
            raise
        finally:
            with self._lock:
                self._waiters -= 1
            self._announce_if_ready()

    def __await__(self):
        return self._wait().__await__()


class BashRunner:
    def __init__(self, rpc, shell=None):
        self.rpc = rpc
        self.shell = shell or ShSDK(rpc)
        self._activity_lock = threading.Lock()
        self._handles = {}
        self._history = deque()
        self.saved = None

    def _finished(self, handle):
        with self._activity_lock:
            handle._reaped.set()
            self._history.append(handle._activity_id)
            if len(self._history) > 64:
                del self._handles[self._history.popleft()]

    def live_count(self):
        with self._activity_lock:
            return len(self._handles) - len(self._history)

    def activity(self, request):
        """Reader-thread control. Never poll a handle or consume its completion notice."""
        action = request["action"]
        reply = {"type": "bash_activity_result", "id": request["id"], "action": action}
        if action == "count":
            return {**reply, "count": self.live_count()}
        if action == "list":
            with self._activity_lock:
                handles = list(self._handles.values())
            rows = []
            for h in handles:
                result = h._result
                duration = result.duration if result else time.monotonic() - h._started
                rows.append({
                    "id": h._activity_id, "command": h.command[:512], "pid": h._process.pid,
                    "startedAt": h._started_at, "durationMs": int(duration * 1000),
                    "status": "finished" if h._reaped.is_set() else "running",
                    "exitCode": result.exit_code if result else None, "persistent": h.persistent,
                })
            reply["activities"] = rows
            # Preserve creation order, dropping the oldest finished rows first.
            excess = _wire_size(reply) - _ACTIVITY_CAP
            if excess > 0:
                for row in sorted(rows, key=lambda r: r["status"] == "running"):
                    rows.remove(row)
                    excess -= _wire_size(row) + 2
                    if excess <= 0:
                        break
            return reply

        key = request.get("activityId")
        if not isinstance(key, str) or not key.strip():
            raise ValueError("activityId is required")
        with self._activity_lock:
            handle = self._handles.get(key)
        if handle is None:
            raise ValueError("Unknown kernel bash activity")
        reply["activity_id"] = key
        if action == "kill":
            reply["killed"] = not handle._reaped.is_set()
            if reply["killed"]:
                handle.kill()
        elif action == "tail":
            lines = request.get("lines", 50)
            if type(lines) is not int or not 1 <= lines <= 200:
                raise ValueError("lines must be between 1 and 200")
            tail = "\n".join(handle._process.output().splitlines()[-lines:])[-_ACTIVITY_CAP:]
            # Account for JSON escaping and UTF-8 without splitting a character.
            lo, hi = 0, len(tail)
            while lo < hi:
                mid = (lo + hi) // 2
                if _wire_size({**reply, "tail": tail[mid:]}) > _ACTIVITY_CAP:
                    lo = mid + 1
                else:
                    hi = mid
            reply["tail"] = tail[lo:]
        else:
            raise ValueError("Unknown kernel bash action")
        return reply

    def _recover(self, context):
        if self.saved is None:
            self.saved = []
            if context.get("directory"):
                for process in PersistentProcess.recover(Path(context["directory"])):
                    record = process.record
                    self.saved.append(BashHandle(self, record["id"], record["command"], process, context))

    def persistent_shells(self):
        if self.saved is None:
            self._recover(self.rpc.host_call_sync("rlm.bash.context", {}))
        return self.saved.copy()

    def __call__(self, command: str, persistent: bool = False, **unknown) -> BashHandle:
        """Start now. Await for a result or keep the handle and read it in a later cell."""
        if unknown:
            raise TypeError("bash() takes command and persistent only. Keep the handle to wait in a later cell. "
                            f"Unsupported options: {', '.join(sorted(unknown))}")
        if not isinstance(command, str) or not command.strip() or "\0" in command:
            raise TypeError("command must be a non-empty shell string")
        if type(persistent) is not bool:
            raise TypeError("persistent must be bool")
        context = self.rpc.host_call_sync("rlm.bash.context", {})
        if persistent and not context.get("directory"):
            raise RuntimeError("persistent=True requires a saved root session")
        cwd = Path.cwd().resolve(strict=True)
        if not cwd.is_relative_to(self.shell._workspace):
            raise PermissionError("rlm.bash requires a cwd inside the workspace")
        approved = self.rpc.host_call_sync("sh.start", {"cmd": command, "cwd": str(cwd), "tty": False})
        if approved is not True:
            raise PermissionError("sh.start was not approved")
        self._recover(context)
        job_id = uuid4().hex
        if persistent:
            proc = PersistentProcess.launch(Path(context["directory"]), job_id, command, cwd)
        else:
            proc = BashTerminal(command, cwd)
        handle = BashHandle(self, job_id, command, proc, context)
        if persistent:
            self.saved.append(handle)
        return handle
