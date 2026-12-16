"""Kernel namespace snapshots (docs/persistence-design.md §6, after prime-agent).

The payload is a magic header followed by one record per variable:
``u32 name length · name · u64 blob length · dill blob``. Each variable is
serialized once and independently, so one unpicklable object only skips
itself; shared references between variables are not preserved.
"""

from __future__ import annotations

import datetime
import io
import json
import os
import sys
import tempfile
import types
from typing import Any, Iterable

MAGIC = b"PYLONKS1"
DEFAULT_MAX_BYTES = 256 * 1024 * 1024
DEFAULT_MAX_VARIABLE_BYTES = 16 * 1024 * 1024


class _SizeLimitExceeded(Exception):
    pass


class _CappedWriter:
    """File-like sink that refuses to grow past ``limit`` bytes."""

    def __init__(self, sink: io.BytesIO, limit: int) -> None:
        self._sink = sink
        self._limit = limit

    def write(self, data: bytes) -> int:
        if self._sink.tell() + len(data) > self._limit:
            raise _SizeLimitExceeded
        return self._sink.write(data)


def _reason(err: BaseException) -> str:
    try:
        text = str(err)
    except Exception:  # noqa: BLE001 - a broken __str__ must not fail the snapshot
        text = ""
    return f"{type(err).__name__}: {text}"[:200]


def _stage(target: str, mode: str):
    """Unique temp file next to ``target`` (renamed over it once complete)."""
    fd, name = tempfile.mkstemp(dir=os.path.dirname(target) or ".", prefix=os.path.basename(target) + ".", suffix=".tmp")
    try:
        os.fchmod(fd, 0o600)
        return os.fdopen(fd, mode), name
    except BaseException:
        os.close(fd)
        raise


def snapshot_namespace(
    ns: dict[str, Any],
    skip_names: Iterable[str],
    path: str,
    manifest_path: str,
    max_bytes: int = DEFAULT_MAX_BYTES,
    max_variable_bytes: int = DEFAULT_MAX_VARIABLE_BYTES,
) -> dict[str, Any]:
    """Writes ``path`` (payload) and ``manifest_path``; the previous pair stays
    intact unless both new files were written completely."""
    try:
        import dill
    except Exception as err:  # noqa: BLE001 - dill is optional at import time
        return {"ok": False, "error": f"dill unavailable: {err}"}
    dill.settings["recurse"] = True

    skip = set(skip_names)
    saved: list[str] = []
    skipped: list[dict[str, str]] = []
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    temps: list[str] = []
    try:
        fh, payload_tmp = _stage(path, "wb")
        temps.append(payload_tmp)
        with fh:
            total = fh.write(MAGIC)
            for name in list(ns.keys()):
                if name.startswith("_") or name in skip:
                    continue
                if name not in ns:
                    skipped.append({"name": name, "reason": "deleted during snapshot"})
                    continue
                try:
                    encoded = name.encode("utf-8")
                except UnicodeEncodeError as err:
                    skipped.append({"name": name, "reason": _reason(err)})
                    continue
                # The record header counts against the total up front, so a
                # finished record can never push the payload over the cap.
                budget = max_bytes - total - 12 - len(encoded)
                limit = min(max_variable_bytes, budget)
                buf = io.BytesIO()
                try:
                    dill.dump(ns[name], _CappedWriter(buf, max(limit, 0)))
                except _SizeLimitExceeded:
                    why = "exceeds per-variable snapshot size cap" if budget >= max_variable_bytes else "exceeds total snapshot size cap"
                    skipped.append({"name": name, "reason": why})
                    continue
                except Exception as err:  # noqa: BLE001 - one bad variable only skips itself
                    skipped.append({"name": name, "reason": _reason(err)})
                    continue
                blob = buf.getvalue()
                fh.write(len(encoded).to_bytes(4, "little"))
                fh.write(encoded)
                fh.write(len(blob).to_bytes(8, "little"))
                fh.write(blob)
                total += 12 + len(encoded) + len(blob)
                saved.append(name)
            fh.flush()
            os.fsync(fh.fileno())

        saved.sort()
        manifest = {
            "saved_names": saved,
            "skipped": skipped,
            "bytes": total,
            "python_version": sys.version.split()[0],
            "ts_ms": int(datetime.datetime.now(datetime.timezone.utc).timestamp() * 1000),
        }
        mh, manifest_tmp = _stage(manifest_path, "w")
        temps.append(manifest_tmp)
        with mh:
            json.dump(manifest, mh, ensure_ascii=False)

        os.replace(payload_tmp, path)
        temps.remove(payload_tmp)
        os.replace(manifest_tmp, manifest_path)
        temps.remove(manifest_tmp)
    except Exception as err:  # noqa: BLE001 - reported to the daemon, never raised into the loop
        return {"ok": False, "error": f"write failed: {_reason(err)}"}
    finally:
        for stale in temps:
            try:
                os.remove(stale)
            except OSError:
                pass
    return {"ok": True, "saved_names": saved, "skipped": skipped, "bytes": total}


class _FileHandlePlaceholder:
    """Stands in for a file object found in a snapshot.

    dill revives file handles by reopening the path with the saved mode, and
    mode "w" would truncate the user's file, so handles are never reopened.
    """

    def __init__(self, name: Any, mode: Any) -> None:
        self.name = name
        self.mode = mode
        self.closed = True

    def __repr__(self) -> str:
        return f"<file {self.name!r} mode {self.mode!r}: not reopened after the kernel restore>"


def _placeholder_filehandle(name: Any = None, mode: Any = None, *args: Any, **kwargs: Any) -> _FileHandlePlaceholder:
    return _FileHandlePlaceholder(name, mode)


def _guarded_unpickler(dill: Any) -> type:
    class GuardedUnpickler(dill.Unpickler):  # type: ignore[misc, name-defined]
        def find_class(self, module: str, name: str) -> Any:
            if name == "_create_filehandle" and module.startswith("dill"):
                return _placeholder_filehandle
            return super().find_class(module, name)

    return GuardedUnpickler


def _is_ptc_code(fn: Any) -> bool:
    return isinstance(fn, types.FunctionType) and fn.__code__.co_filename == "<ptc>"


def _rebind_function(fn: Any, ns: dict[str, Any]) -> Any:
    """Recreates a function defined in a ``<ptc>`` cell with ``ns`` as globals.

    Separate per-variable dill records embed a private copy of the globals a
    function referenced at snapshot time, so without rebinding ``get_x()``
    would keep returning the old ``x`` after the REPL assigns a new one.
    """
    if not _is_ptc_code(fn):
        return fn
    try:
        clone = types.FunctionType(fn.__code__, ns, fn.__name__, fn.__defaults__, fn.__closure__)
        clone.__kwdefaults__ = fn.__kwdefaults__
        clone.__annotations__ = fn.__annotations__
        clone.__dict__.update(fn.__dict__)
        clone.__qualname__ = fn.__qualname__
        clone.__doc__ = fn.__doc__
        clone.__module__ = fn.__module__
        return clone
    except Exception:  # noqa: BLE001 - keep the originally loaded function
        return fn


def _rebind_class(cls: Any, ns: dict[str, Any]) -> None:
    """Rebinds ``<ptc>``-defined methods of a restored class to ``ns``."""
    try:
        attrs = list(vars(cls).items())
    except Exception:  # noqa: BLE001
        return
    for attr_name, attr in attrs:
        try:
            if _is_ptc_code(attr):
                setattr(cls, attr_name, _rebind_function(attr, ns))
            elif isinstance(attr, (staticmethod, classmethod)) and _is_ptc_code(attr.__func__):
                setattr(cls, attr_name, type(attr)(_rebind_function(attr.__func__, ns)))
            elif isinstance(attr, property):
                fget = _rebind_function(attr.fget, ns) if attr.fget is not None else None
                fset = _rebind_function(attr.fset, ns) if attr.fset is not None else None
                fdel = _rebind_function(attr.fdel, ns) if attr.fdel is not None else None
                if fget is not None or fset is not None or fdel is not None:
                    if (fget is not attr.fget) or (fset is not attr.fset) or (fdel is not attr.fdel):
                        setattr(cls, attr_name, property(fget, fset, fdel, attr.__doc__))
            elif issubclass(type(attr), type) and attr is not cls:
                _rebind_class(attr, ns)
        except Exception:  # noqa: BLE001 - one attribute must not fail the restore
            continue


def _bind_restored(value: Any, ns: dict[str, Any]) -> Any:
    if _is_ptc_code(value):
        return _rebind_function(value, ns)
    if issubclass(type(value), type):
        _rebind_class(value, ns)
    return value


def restore_namespace(
    ns: dict[str, Any],
    path: str,
    manifest_path: str | None = None,
    max_bytes: int = DEFAULT_MAX_BYTES,
    max_variable_bytes: int = DEFAULT_MAX_VARIABLE_BYTES,
) -> dict[str, Any]:
    """Loads every record of ``path`` into ``ns``; a record that fails to load
    is reported and skipped."""
    try:
        import dill
    except Exception as err:  # noqa: BLE001
        return {"ok": False, "error": f"dill unavailable: {err}", "restored": [], "failed": [], "unsaved": []}
    unpickler = _guarded_unpickler(dill)

    unsaved: list[dict[str, str]] = []
    if manifest_path:
        try:
            with open(manifest_path, encoding="utf-8") as mf:
                unsaved = list(json.load(mf).get("skipped", []))
        except (OSError, ValueError, AttributeError):
            unsaved = []

    restored: list[str] = []
    failed: list[dict[str, str]] = []
    try:
        size = os.path.getsize(path)
        if size > max_bytes + 64:
            return {"ok": False, "error": "snapshot exceeds the size cap", "restored": [], "failed": [], "unsaved": unsaved}
        with open(path, "rb") as fh:
            if fh.read(len(MAGIC)) != MAGIC:
                return {"ok": False, "error": "not a kernel snapshot", "restored": [], "failed": [], "unsaved": unsaved}
            while True:
                head = fh.read(4)
                if not head:
                    break
                if len(head) < 4:
                    raise ValueError("truncated record header")
                name = fh.read(int.from_bytes(head, "little")).decode("utf-8")
                blob_len = int.from_bytes(fh.read(8), "little")
                if blob_len > max_variable_bytes:
                    fh.seek(blob_len, os.SEEK_CUR)
                    failed.append({"name": name, "reason": "exceeds per-variable snapshot size cap"})
                    continue
                blob = fh.read(blob_len)
                if len(blob) < blob_len:
                    raise ValueError("truncated record")
                try:
                    value = unpickler(io.BytesIO(blob)).load()
                    ns[name] = _bind_restored(value, ns)
                    restored.append(name)
                except Exception as err:  # noqa: BLE001 - one bad record only skips itself
                    failed.append({"name": name, "reason": _reason(err)})
    except (OSError, ValueError, UnicodeDecodeError) as err:
        return {"ok": False, "error": _reason(err), "restored": restored, "failed": failed, "unsaved": unsaved}
    return {"ok": True, "restored": restored, "failed": failed, "unsaved": unsaved}
