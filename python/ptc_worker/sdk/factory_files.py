"""Copy file ports into the child's host-assigned artifact directory before publishing them."""

from __future__ import annotations

import os
import shutil
import stat
from contextlib import ExitStack
from pathlib import Path
from uuid import uuid4

from .factory_machine import MachineError, identifier

# The host starts the worker in its workspace. Capture both roots before a REPL
# cell can change cwd or environment. Only the input path follows os.chdir().
_WORKSPACE = Path.cwd().resolve()
_SESSION_DIR = os.environ.get("RLM_SESSION_DIR")


def _directory(parent, name):
    path = parent / name
    if path.is_symlink():
        raise MachineError(f"{path}: refusing to publish through a symlink")
    path.mkdir(exist_ok=True)
    return path


async def publish(rpc, values, schema, cwd):
    """Publish one host merge. An unsuccessful merge leaves prior copies untouched."""
    sources = {}
    for port, raw in values.items():
        if schema[port] != "file":
            continue
        identifier(port, "file output")
        if not _SESSION_DIR:
            raise MachineError(f"outputs.{port}: missing host session directory")
        try:
            source = (cwd / raw).resolve(strict=True)
            if not source.is_relative_to(_WORKSPACE):
                raise PermissionError("source must stay inside the workspace")
            if not await rpc.host_call_async("fs.exists", {"path": str(source)}):
                raise FileNotFoundError("file unavailable")
            if not stat.S_ISREG(source.stat().st_mode):
                raise ValueError("expected a regular file")
        except (OSError, RuntimeError, ValueError) as exc:
            raise MachineError(f"outputs.{port}: cannot read {raw!r}: {exc}") from exc
        sources[port] = source

    with ExitStack() as rollback:
        if sources:
            session = Path(_SESSION_DIR)
            if session.is_symlink() or not session.is_absolute():
                raise MachineError("Invalid host session directory")
            session.mkdir(parents=True, exist_ok=True)
            root = _directory(session, "factory-files")
            emit_id = uuid4().hex
            for port, source in sources.items():
                try:
                    directory = _directory(root, port) / emit_id
                    directory.mkdir()
                    rollback.callback(directory.rmdir)
                    target = directory / source.name
                    with source.open("rb") as reader, target.open("xb") as writer:
                        rollback.callback(target.unlink, missing_ok=True)
                        shutil.copyfileobj(reader, writer)
                    values[port] = str(target)
                except OSError as exc:
                    raise MachineError(f"outputs.{port}: cannot copy {source}: {exc}") from exc
        await rpc.host_call_async("rlm.factory.emit", {"values": values})
        rollback.pop_all()


def verify_copies(outputs, schema, session_dir):
    """Use the scheduler's own session directory, never a root chosen by a child."""
    for port, kind in schema.items():
        if kind != "file" or port not in outputs:
            continue
        if not session_dir:
            raise MachineError(f"outputs.{port}: missing child session directory")
        root = Path(session_dir).resolve() / "factory-files" / port
        path = Path(outputs[port])
        try:
            real = path.resolve(strict=True)
            if not path.is_absolute() or real.parent.parent != root or not real.is_file():
                raise MachineError(f"outputs.{port}: expected a copy under {root}")
        except (OSError, RuntimeError) as exc:
            raise MachineError(f"outputs.{port}: missing file copy: {exc}") from exc
