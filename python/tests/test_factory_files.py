"""Factory SDK publication and lifecycle tests using only a temporary local workspace."""

import asyncio
import sys
import tempfile
import unittest
from contextlib import chdir
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk import factory_files
from ptc_worker.sdk.factory import FactorySDK
from ptc_worker.sdk.factory_machine import MachineError
from ptc_worker.sdk.rlm import RlmSDK


class Host:
    def __init__(self):
        self.values = {}
        self.schema = {"left": "file", "right": "file", "count": "int"}
        self.reject = None

    async def host_call_async(self, method, args):
        if method == self.reject:
            raise RuntimeError("host denied")
        if method == "rlm.factory.context":
            return {"inputs": {}, "outputs": self.schema}
        if method == "fs.exists":
            return Path(args["path"]).exists()
        if method == "rlm.factory.emit":
            self.values.update(args["values"])
            return None
        raise AssertionError(method)


class FactoryFileTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.session = self.root / "session"
        self.ws = self.root / "ws"
        self.sub = self.ws / "nested"
        self.sub.mkdir(parents=True)
        self.source = self.sub / "binary file"
        self.source.write_bytes(b"\x00\xffinitial")
        self.enterContext(patch.object(factory_files, "_SESSION_DIR", str(self.session)))
        self.enterContext(patch.object(factory_files, "_WORKSPACE", self.ws))
        self.host = Host()
        self.rlm = RlmSDK(self.host)

    async def test_repeated_emits_publish_distinct_copies_and_merge_partial_receipts(self):
        with chdir(self.sub):
            receipt = await self.rlm.factory.emit(left=Path(self.source.name))
        self.assertEqual(receipt, {"accepted": ["left"], "missing": ["right", "count"]})
        original = Path(self.host.values["left"])
        self.assertEqual(original.parent.parent, self.session / "factory-files/left")
        self.source.write_bytes(b"new")
        receipt = await self.rlm.factory.emit(right=str(self.source), count=2)
        self.assertEqual(receipt, {"accepted": ["right", "count"], "missing": []})
        await self.rlm.factory.emit(left=self.source)
        self.assertNotEqual(Path(self.host.values["left"]), original)
        self.assertEqual(original.read_bytes(), b"\x00\xffinitial")
        self.assertEqual(Path(self.host.values["left"]).read_bytes(), b"new")
        self.assertEqual(self.host.values["count"], 2)
        factory_files.verify_copies(self.host.values, self.host.schema, self.session)
        with self.assertRaisesRegex(MachineError, "expected a copy"):
            factory_files.verify_copies({"left": str(self.source)}, self.host.schema, self.session)

    async def test_denied_invalid_or_unreadable_batch_does_not_replace_any_accepted_values(self):
        await self.rlm.factory.emit(left=self.source, count=1)
        old = self.host.values.copy()
        outside = self.root / "personal"
        outside.write_text("untouched")
        link = self.ws / "link"
        link.symlink_to(outside)
        for invalid in (outside, link, self.sub, self.ws / "missing"):
            with self.subTest(path=invalid), self.assertRaisesRegex(MachineError, "outputs.right"):
                await self.rlm.factory.emit(count=2, left=self.source, right=invalid)
        with self.assertRaisesRegex(MachineError, "outputs.count"):
            await self.rlm.factory.emit(left=self.source, count=False)
        with self.assertRaisesRegex(MachineError, "at least one"):
            await self.rlm.factory.emit()
        for reject in ("fs.exists", "rlm.factory.emit"):
            self.host.reject = reject
            with self.assertRaisesRegex((RuntimeError, MachineError), "host denied"):
                await self.rlm.factory.emit(left=self.source, right=self.source, count=3)
        self.assertEqual(self.host.values, old)
        self.assertEqual(list(self.session.rglob(self.source.name)), [Path(old["left"])])
        self.assertEqual(outside.read_text(), "untouched")

    async def test_emit_checks_all_ports_before_copying_and_keeps_prior_receipts(self):
        self.host.schema["meta"] = "json"
        await self.rlm.factory.emit(count=3)
        with self.assertRaises(MachineError) as refused:
            await self.rlm.factory.emit(left=self.source, count=False, meta=None, extra=42)
        self.assertEqual(str(refused.exception).splitlines(), [
            "outputs.count: expected int, got bool",
            "outputs.meta: null is not a value",
            "outputs.extra: undeclared port",
        ])
        self.assertFalse(self.session.exists())
        self.assertEqual(self.host.values, {"count": 3})
        receipt = await self.rlm.factory.emit(meta=[None, 0, False])
        self.assertEqual(receipt["missing"], ["left", "right"])

    async def test_preexisting_user_file_and_target_symlink_are_never_overwritten(self):
        port = self.session / "factory-files/left"
        target = port / "existing" / self.source.name
        target.parent.mkdir(parents=True)
        target.write_text("user contents")
        with patch.object(factory_files, "uuid4") as new_id:
            new_id.return_value.hex = "existing"
            with self.assertRaisesRegex(MachineError, "cannot copy"):
                await self.rlm.factory.emit(left=self.source)
        (port.parent / "right").symlink_to(target.parent)
        with self.assertRaisesRegex(MachineError, "symlink"):
            await self.rlm.factory.emit(left=self.source, right=self.source)
        self.assertEqual(target.read_text(), "user contents")
        self.assertEqual(list(port.iterdir()), [target.parent])
        self.assertEqual(self.host.values, {})

    async def test_resident_keeps_parallel_slot_and_managed_checkpoint_until_cancelled(self):
        self.session.mkdir()
        (self.session / "prompt.md").write_text("Observe.")
        body = '''format=1
name="watch"
version=1
description="Observe"
[run]
max_parallel=1
[states.watch]
entry=true
resident=true
agent={prompt="prompt.md"}
'''
        manifest = self.session / "machine.toml"
        manifest.write_text(body + '[states.task]\nentry=true\nagent={prompt="prompt.md"}\n')
        host = AsyncMock()
        host.spawn.return_value = {"id": "watcher", "session_id": "child"}
        sdk = FactorySDK(host, None)
        report = await sdk.run(self.session)
        self.assertEqual(report["status"], "failed")
        self.assertIn("max_parallel", report["reason"])
        host.collect.assert_not_called()
        manifest.write_text(body)
        machine = sdk._library.load(self.session)
        admitted = asyncio.Event()

        async def progress(report, checkpoint):
            if report["states"]["watch"]["status"] == "resident":
                self.assertIn("watch", checkpoint["bindings"])
                admitted.set()

        work = asyncio.create_task(sdk._run_machine(machine, None, progress=progress))
        try:
            await asyncio.wait_for(admitted.wait(), timeout=2)
            self.assertFalse(work.done())
        finally:
            work.cancel()
            await asyncio.gather(work, return_exceptions=True)
        host.collect.assert_not_called()
