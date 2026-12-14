"""Observe successful built-in stream writes and sample the same inode on close.

A concurrent in-place writer can contribute bytes between these observations.
Child processes, native extensions and handles still open at cell end need the
whole-turn restore option. Observations belong to the executing kernel thread.
"""

from __future__ import annotations

import hashlib
import io
import os
import stat
import sys
import threading
import types
import weakref
from contextlib import contextmanager

_ABSENT = "0" * 40
_MAX_BYTES = 50 * 1024 * 1024  # Shadow Git's individual file limit.
_local = threading.local()


def _blob(path, identity=None):
    try:
        # Use an fd so the kernel's own undo sampling never counts as a user read.
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK), "rb") as stream:
            info = os.fstat(stream.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_size > _MAX_BYTES:
                return None
            if identity is not None and identity != (info.st_dev, info.st_ino):
                return None  # An editor replaced the inode opened by Python.
            data = stream.read(info.st_size + 1)
            if len(data) != info.st_size:
                return None
            digest = hashlib.sha1(b"blob %d\0" % len(data))
            digest.update(data)
            return digest.hexdigest()
    except FileNotFoundError:
        return _ABSENT if identity is None else None
    except (OSError, ValueError):
        return None


class _Writes:
    def __init__(self, workspace, report):
        self.workspace = os.path.realpath(workspace)
        self.report = report
        self.opened = {}
        self.handles = {}
        self.monitoring = False

    def opened_for_write(self, path):
        path = os.path.realpath(os.fsdecode(path))
        if os.path.commonpath((self.workspace, path)) != self.workspace:
            return
        self.opened[path] = _blob(path)
        if _tool is not None and not self.monitoring:
            monitor = sys.monitoring
            monitor.set_events(_tool, monitor.events.CALL | monitor.events.C_RETURN | monitor.events.C_RAISE)
            self.monitoring = True

    def wrote(self, stream):
        if not self.opened or not isinstance(stream.name, (str, bytes)):
            return
        path = os.path.realpath(os.fsdecode(stream.name))
        before = self.opened.pop(path, None)
        if before is None:
            return
        info = os.fstat(stream.fileno())
        handle = weakref.ref(stream, self.closed)
        self.handles[handle] = path, before, (info.st_dev, info.st_ino)

    def closed(self, handle):
        evidence = self.handles.pop(handle, None)
        if evidence is None:
            return
        path, before, identity = evidence
        after = _blob(path, identity)
        if after is not None and after != before:
            self.report({"type": "workspace_write", "path": os.path.relpath(path, self.workspace),
                         "before": before, "after": after})


def _audit(event, args):
    if event != "open" or not isinstance(args[0], (str, bytes)):
        return
    observer = getattr(_local, "writes", None)
    if observer is None:
        return
    try:
        if args[2] & (os.O_WRONLY | os.O_RDWR):
            observer.opened_for_write(args[0])
        elif observer.record_read and args[1] and args[1].startswith("r"):
            path = os.path.realpath(os.fsdecode(args[0]))
            if os.path.commonpath((observer.workspace, path)) == observer.workspace:
                observer.record_read(path)
    except (OSError, ValueError):
        pass


def _returned(code, offset, func, arg0):
    if type(func) not in (types.BuiltinMethodType, types.MethodDescriptorType):
        return
    name = func.__name__
    if name not in ("write", "writelines", "truncate", "close", "__exit__"):
        return
    stream = func.__self__ if type(func) is types.BuiltinMethodType else arg0
    if type(stream) not in (io.TextIOWrapper, io.BufferedWriter, io.BufferedRandom, io.FileIO):
        return
    observer = getattr(_local, "writes", None)
    if observer is None:
        return
    try:
        if name in ("close", "__exit__"):
            observer.closed(weakref.ref(stream))
        else:
            observer.wrote(stream)
    except (OSError, ValueError):
        pass


def _install():
    # Use one of the IDs reserved for other tools. Leave existing monitors alone.
    monitor = getattr(sys, "monitoring", None)
    if monitor is not None:
        for tool in (3, 4):
            if monitor.get_tool(tool) is None:
                monitor.use_tool_id(tool, "pylon file undo")
                monitor.register_callback(tool, monitor.events.C_RETURN, _returned)
                return tool
    return None


_tool = _install()
sys.addaudithook(_audit)


@contextmanager
def observe_writes(workspace, report, record_read=None):
    observer = _Writes(workspace, report)
    observer.record_read = record_read
    _local.writes = observer
    try:
        yield
    finally:
        _local.writes = None
        if observer.monitoring:
            sys.monitoring.set_events(_tool, 0)
        # A handle that outlives the cell has no known final bytes.
        observer.handles.clear()
