from __future__ import annotations

import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))

from ptc_worker.rpc import RpcTransport
from ptc_worker.runtime import PtcRuntime
from ptc_worker.state import MAGIC, restore_namespace, snapshot_namespace

HAS_DILL = importlib.util.find_spec("dill") is not None


class _MemoryStream:
    def write(self, data: str) -> int:
        return len(data)

    def flush(self) -> None:
        pass


@unittest.skipUnless(HAS_DILL, "dill is required for kernel snapshot tests")
class TestKernelState(unittest.TestCase):
    def make_runtime(self) -> PtcRuntime:
        rpc = RpcTransport(proto_in=io.StringIO(""), proto_out=_MemoryStream())
        rt = PtcRuntime(rpc=rpc)
        self.addCleanup(rt._loop.close)
        return rt

    def test_roundtrip_scalars_collections_functions_and_classes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "kernel-state.dill")
            manifest = os.path.join(tmp, "kernel-state.json")

            rt1 = self.make_runtime()
            code = "\n".join(
                [
                    "x = 42",
                    "items = {'a': [1, 2, 3]}",
                    "def add_k(v):",
                    "    return v + x",
                    "class Box:",
                    "    def __init__(self, v):",
                    "        self.v = v",
                    "    def read(self):",
                    "        return self.v * 2",
                    "box = Box(7)",
                ]
            )
            self.assertTrue(rt1.execute_turn("t1", code)["ok"])

            snap = snapshot_namespace(rt1.namespace, rt1._reserved_keys, path, manifest)
            self.assertTrue(snap["ok"], snap)
            self.assertEqual(snap["skipped"], [])
            self.assertEqual(set(snap["saved_names"]), {"x", "items", "add_k", "Box", "box"})
            for sdk_key in ("skills", "mcp", "McpToolError"):
                self.assertIn(sdk_key, rt1._reserved_keys)
                self.assertNotIn(sdk_key, snap["saved_names"])

            rt2 = self.make_runtime()
            rest = restore_namespace(rt2.namespace, path, manifest)
            self.assertTrue(rest["ok"], rest)
            self.assertEqual(rest["failed"], [])
            self.assertEqual(set(rest["restored"]), {"x", "items", "add_k", "Box", "box"})
            for sdk_key in ("skills", "mcp", "McpToolError"):
                self.assertIn(sdk_key, rt2.namespace)

            check = rt2.execute_turn("t2", "add_k(box.read())")
            self.assertTrue(check["ok"], check)
            self.assertEqual(check["stdout"], "56\n")

    def test_unpicklable_variable_skips_only_itself(self) -> None:
        import socket

        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "kernel-state.dill")
            manifest = os.path.join(tmp, "kernel-state.json")

            rt1 = self.make_runtime()
            res = rt1.execute_turn("t1", "import socket\ngood = 'ok'\nbad = socket.socket()")
            self.assertTrue(res["ok"], res)
            self.addCleanup(rt1.namespace["bad"].close)
            self.assertIsInstance(rt1.namespace["bad"], socket.socket)

            snap = snapshot_namespace(rt1.namespace, rt1._reserved_keys, path, manifest)
            self.assertTrue(snap["ok"], snap)
            self.assertIn("good", snap["saved_names"])
            self.assertEqual([s["name"] for s in snap["skipped"]], ["bad"])

            with open(manifest, encoding="utf-8") as fh:
                mf = json.load(fh)
            self.assertEqual([s["name"] for s in mf["skipped"]], ["bad"])

            rt2 = self.make_runtime()
            rest = restore_namespace(rt2.namespace, path, manifest)
            self.assertTrue(rest["ok"], rest)
            self.assertIn("good", rest["restored"])
            self.assertNotIn("bad", rest["restored"])
            self.assertEqual([s["name"] for s in rest["unsaved"]], ["bad"])
            self.assertEqual(rt2.namespace["good"], "ok")
            self.assertNotIn("bad", rt2.namespace)

    def test_size_caps_skip_oversized_variables(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "kernel-state.dill")
            manifest = os.path.join(tmp, "kernel-state.json")

            rt1 = self.make_runtime()
            res = rt1.execute_turn("t1", "small = 'hi'\nbig = 'x' * 5000")
            self.assertTrue(res["ok"], res)

            snap = snapshot_namespace(
                rt1.namespace,
                rt1._reserved_keys,
                path,
                manifest,
                max_bytes=10_000,
                max_variable_bytes=500,
            )
            self.assertTrue(snap["ok"], snap)
            skipped = {s["name"]: s["reason"] for s in snap["skipped"]}
            self.assertIn("big", skipped)
            self.assertIn("per-variable", skipped["big"])
            self.assertIn("small", snap["saved_names"])

            rt2 = self.make_runtime()
            res2 = rt2.execute_turn("t1", "a = 'a' * 50\nb = 'b' * 50\nc = 'c' * 50")
            self.assertTrue(res2["ok"], res2)
            snap2 = snapshot_namespace(
                rt2.namespace,
                rt2._reserved_keys,
                path,
                manifest,
                max_bytes=150,
                max_variable_bytes=500,
            )
            self.assertTrue(snap2["ok"], snap2)
            self.assertLessEqual(snap2["bytes"], 150)
            self.assertTrue(any("total snapshot size cap" in s["reason"] for s in snap2["skipped"]))

    def test_guarded_unpickler_does_not_truncate_open_write_handle(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            target = os.path.join(tmp, "keep.txt")
            path = os.path.join(tmp, "kernel-state.dill")
            manifest = os.path.join(tmp, "kernel-state.json")

            rt1 = self.make_runtime()
            res = rt1.execute_turn("t1", f"fh = open({target!r}, 'w')\nfh.write('important')\nfh.flush()")
            self.assertTrue(res["ok"], res)
            rt1.namespace["fh"].close()
            # Reopen in 'w' mode for snapshot; GuardedUnpickler must not reopen on restore.
            rt1.namespace["fh"] = open(target, "w")
            try:
                snap = snapshot_namespace(rt1.namespace, rt1._reserved_keys, path, manifest)
                self.assertTrue(snap["ok"], snap)
            finally:
                rt1.namespace["fh"].close()

            with open(target, "w", encoding="utf-8") as out:
                out.write("user-modified-content")

            rt2 = self.make_runtime()
            rest = restore_namespace(rt2.namespace, path, manifest)
            self.assertTrue(rest["ok"], rest)
            self.assertIn("fh", rest["restored"])
            self.assertTrue(rt2.namespace["fh"].closed)
            self.assertIn("not reopened", repr(rt2.namespace["fh"]))
            with open(target, encoding="utf-8") as check:
                self.assertEqual(check.read(), "user-modified-content")

    def test_corrupt_magic_returns_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "kernel-state.dill")
            with open(path, "wb") as fh:
                fh.write(b"BADMAGIC")
            self.assertNotEqual(MAGIC, b"BADMAGIC")
            rest = restore_namespace({}, path)
            self.assertFalse(rest["ok"])
            self.assertIn("not a kernel snapshot", rest["error"])


if __name__ == "__main__":
    unittest.main()
