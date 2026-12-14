"""Process groups for rlm.bash. The caller authorizes the command before starting either kind."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import threading
import time
from contextlib import suppress
from pathlib import Path
from uuid import uuid4

from .terminal import Terminal

_HEAD = 512 * 1024
_TAIL = 3 * _HEAD


def _environment():
    return {**os.environ, "TERM": "dumb", "NO_COLOR": "1", "CLICOLOR": "0", "FORCE_COLOR": "0",
            "GIT_TERMINAL_PROMPT": "0", "GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true",
            "GIT_PAGER": "cat", "PAGER": "cat", "EDITOR": "true", "VISUAL": "true",
            "SSH_ASKPASS_REQUIRE": "never", "DEBIAN_FRONTEND": "noninteractive"}


def _text(head, tail, size):
    omitted = size - len(head) - len(tail)
    marker = f"\n[... {omitted} bytes omitted ...]\n".encode() if omitted else b""
    return (head + marker + tail).decode("utf-8", "replace")


class BashTerminal(Terminal):
    """Use the same pipe watcher and shutdown registry as sh.start, with a non-consuming buffer."""

    def __init__(self, command, cwd):
        self._head, self._tail, self._size = bytearray(), bytearray(), 0
        # One short frame in the output pipe orders the foreground status
        # with respect to bytes already written. Keep the shell alive for
        # background jobs so Terminal can still signal and reap the group.
        token = uuid4().hex
        self._marker = "\x1e" + token
        self._partial = ""
        script = f"""exec 9>&1
{{
:
{command}
}} 9>&-
__pylon_status=$?
\\set +x
\\builtin printf '\\036{token}%03d\\037' "$__pylon_status" >&9
exec 9>&-
\\builtin wait
exit "$__pylon_status"
"""
        super().__init__(script, cwd, False, shell="/bin/bash", env=_environment())
        self._input.close()

    def _append(self, text):
        if self._marker is not None:
            text, self._partial = self._partial + text, ""
            start = text.find(self._marker)
            end = start + len(self._marker)
            if start >= 0 and len(text) >= end + 4 and text[end:end + 3].isdigit() and text[end + 3] == "\x1f":
                self._store(text[:start])
                self._marker = None
                self._finish(int(text[end:end + 3]), None, foreground=True)
                text = text[end + 4:]
            else:
                # A pipe read can end anywhere inside the frame.
                start = text.rfind("\x1e", -len(self._marker) - 3)
                if start >= 0 and (self._marker.startswith(text[start:]) or text.startswith(self._marker, start)):
                    text, self._partial = text[:start], text[start:]
        self._store(text)

    def _store(self, text):
        data = text.encode()
        with self._lock:
            self._size += len(data)
            available = _HEAD - len(self._head)
            self._head.extend(data[:available])
            self._tail.extend(data[available:])
            if len(self._tail) > _TAIL:
                del self._tail[:-_TAIL]

    def output(self):
        with self._lock:
            return _text(self._head, self._tail, self._size)

    def start(self, terminals, finish):
        def completed(proc):
            terminals.discard(proc)
            # exit, exec and signals can skip the frame entirely.
            self._store(self._partial)
            finish(proc.returncode, proc._error)

        self._finish = finish
        terminals.add(self)
        self._start_reader(completed)

    def send(self, sig):
        if self.returncode is None:
            self._signal(sig)


def identity(pid):
    """Resolve the recorded process start before signalling across a kernel restart."""
    if sys.platform.startswith("linux"):
        try:
            stat = Path(f"/proc/{pid}/stat").read_text()
        except FileNotFoundError:
            return None
        fields = stat[stat.rindex(")") + 2:].split()
        return None if fields[0] == "Z" else fields[19]
    result = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "stat=", "-o", "lstart="],
                            env={**os.environ, "LC_ALL": "C", "TZ": "UTC"}, capture_output=True,
                            timeout=5, text=True)
    if result.returncode == 1 and not result.stderr:
        return None
    if result.returncode or not result.stdout.strip():
        raise RuntimeError(f"Cannot verify persistent shell {pid}: {result.stderr.strip()}")
    state, stamp = result.stdout.strip().split(None, 1)
    return None if state.startswith("Z") else stamp


# The outer shell owns the exit file even for a user command containing
# 'exit' or 'exec'. EOF on the launch pipe aborts an unregistered command.
_WRAPPER = """
IFS= read -r ready || exit 125
/bin/bash -c "$1" </dev/null
status=$?
printf '%s\\n' "$status" > "$2.tmp" && /bin/mv "$2.tmp" "$2"
exit "$status"
"""


class PersistentProcess:
    """A detached, non-interactive Bash group under the kernel's existing sandbox."""

    def __init__(self, directory: Path, record, proc=None):
        self.record = record
        self.pid = record["pid"]
        self._proc = proc
        self.base = directory / record["id"]
        self._lock = threading.Lock()
        self._output = None

    @classmethod
    def launch(cls, directory, job_id, command, cwd):
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        base = directory / job_id
        script = command + '\n__pylon_status=$?\nwait\nexit "$__pylon_status"\n'
        fd = os.open(base.with_suffix(".out"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as out:
            proc = subprocess.Popen(
                ["/bin/bash", "-c", _WRAPPER, "pylon-bash", script, str(base.with_suffix(".rc"))],
                env=_environment(), cwd=cwd, start_new_session=True,
                stdin=subprocess.PIPE, stdout=out, stderr=subprocess.STDOUT,
            )
        try:
            stamp = identity(proc.pid)
            if not stamp:
                raise RuntimeError("Cannot verify persistent shell identity")
            record = {"id": job_id, "pid": proc.pid, "identity": stamp, "started": time.time(), "command": command}
            temporary = base.with_suffix(".tmp")
            temporary.write_text(json.dumps(record))
            temporary.replace(base.with_suffix(".json"))
            proc.stdin.write(b"start\n")
            proc.stdin.close()
        except BaseException:
            with suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            proc.stdin.close()
            proc.wait()
            for suffix in (".out", ".json", ".tmp"):
                base.with_suffix(suffix).unlink(missing_ok=True)
            raise
        return cls(directory, record, proc)

    @classmethod
    def recover(cls, directory):
        records = [json.loads(path.read_text()) for path in directory.glob("*.json")]
        return [cls(directory, rec) for rec in sorted(records, key=lambda row: row["started"])]

    def _read(self):
        with self.base.with_suffix(".out").open("rb") as stream:
            size = stream.seek(0, os.SEEK_END)
            stream.seek(0)
            head = stream.read(min(size, _HEAD))
            stream.seek(max(len(head), size - _TAIL))
            return _text(head, stream.read(min(_TAIL, size - len(head))), size)

    def output(self):
        with self._lock:
            return self._output if self._output is not None else self._read()

    def send(self, sig):
        with self._lock:
            if self._output is None and identity(self.pid) == self.record["identity"]:
                with suppress(ProcessLookupError):
                    os.killpg(self.pid, sig)

    def _watch(self, finish):
        rc = self.base.with_suffix(".rc")
        try:
            if self._proc is not None:
                self._proc.wait()
            else:
                while not rc.exists() and identity(self.pid) == self.record["identity"]:
                    time.sleep(0.25)
            code = int(rc.read_text()) if rc.exists() else -1
            with self._lock:
                self._output = self._read()
        except Exception as exc:
            finish(None, exc)
            return
        finish(code, None)

    def start(self, terminals, finish):
        threading.Thread(target=self._watch, args=(finish,), name="persistent-bash", daemon=True).start()

    def retire(self):
        # The handle owns a copy of the final output. Retire on consumption
        # or successful delivery, leaving offline completions for the next boot.
        for suffix in (".json", ".rc", ".out"):
            self.base.with_suffix(suffix).unlink(missing_ok=True)
