"""One isolated Python call per Factory attempt, gated like a kernel terminal."""

from __future__ import annotations

import asyncio
import importlib.util
import inspect
import json
import os
import shlex
import signal
import sys
from pathlib import Path


# The node process runs in its own session, so killing the kernel's process
# group does not reach it. This pipe reader watches the kernel instead: EOF
# (kernel exited or was SIGKILLed) kills the node's group. Writing one byte
# disarms it before a normal completion, when the pid could be reused.
_WATCH = """
import os, signal, sys
if not os.read(0, 1):
    try:
        os.killpg(int(sys.argv[1]), signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
"""


class PythonFailure(RuntimeError):
    """The function ran, but its attempt did not produce a usable result."""


async def call_python(rpc, root, target, inputs, timeout):
    file, function = target.rsplit(":", 1)
    path = (root / file).resolve()
    if not path.is_relative_to(root):
        raise PermissionError(f"{file} must stay inside the machine directory")
    argv = [sys.executable, "-I", "-B", str(Path(__file__).resolve()), str(path), function]
    cwd = os.getcwd()
    # sh.start approves a kernel-local process in the current sandbox. It
    # rejects a hook rewrite and a cwd outside the workspace. Never escalate.
    approved = await rpc.host_call_async("sh.start", {"cmd": shlex.join(argv), "cwd": cwd, "tty": False})
    if approved is not True:
        raise PermissionError(f"execution of {target} was not approved")
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PYLON_", "RLM_"))}
    proc = await asyncio.create_subprocess_exec(
        *argv, cwd=cwd, env=env, start_new_session=True,
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
    )
    watcher = await asyncio.create_subprocess_exec(
        sys.executable, "-I", "-S", "-c", _WATCH, str(proc.pid),
        stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.DEVNULL, start_new_session=True,
    )
    try:
        try:
            async with asyncio.timeout(timeout):
                stdout, stderr = await proc.communicate(json.dumps(inputs, allow_nan=False).encode())
        except BaseException:
            # A subprocess may still hold a pipe open after its parent exited.
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            await proc.wait()
            raise
    finally:
        # Disarm the watcher before the pid can be reused, then reap it.
        if watcher.stdin is not None:
            try:
                watcher.stdin.write(b".")
                await watcher.stdin.drain()
                watcher.stdin.close()
            except (BrokenPipeError, ConnectionError):
                pass
        try:
            await asyncio.wait_for(watcher.wait(), timeout=2)
        except asyncio.TimeoutError:
            watcher.kill()
            await watcher.wait()
    if proc.returncode:
        detail = stderr.decode("utf-8", "replace").strip()[-2000:]
        raise PythonFailure(f"{target} exited with code {proc.returncode}: {detail}")
    try:
        return json.loads(stdout)
    except ValueError as exc:
        raise PythonFailure(f"{target} did not return one JSON object") from exc


def main():
    path = Path(sys.argv[1])
    function = sys.argv[2]
    inputs = json.load(sys.stdin.buffer)
    # Reserve the result stream before loading the node. Import-time prints
    # and writes by subprocesses must not become part of the returned JSON.
    with os.fdopen(os.dup(1), "w", encoding="utf-8") as result:
        os.dup2(2, 1)
        sys.stdout = sys.stderr
        sys.path[:0] = [str(path.parent), os.getcwd()]
        spec = importlib.util.spec_from_file_location(path.stem, path)
        module = importlib.util.module_from_spec(spec)
        sys.modules.setdefault(path.stem, module)
        spec.loader.exec_module(module)
        value = getattr(module, function)(inputs)
        if inspect.iscoroutine(value):
            value = asyncio.run(value)
        if not isinstance(value, dict):
            raise TypeError("Python state must return a dict of output ports")
        json.dump(value, result, allow_nan=False)


if __name__ == "__main__":
    main()
