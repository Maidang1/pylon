"""Use real process groups and cell boundaries, including a kernel that exits mid-command."""

from __future__ import annotations

import asyncio
import contextlib
import json
import os
import pickle
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

PYTHON = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PYTHON))
from ptc_worker.runtime import PtcRuntime
from ptc_worker.sdk.bash import BashResult, BashSnapshot, yield_seconds
from ptc_worker.sdk.rlm import RlmSDK


class Host:
    def __init__(self, root):
        self.directory = str(root / "artifacts")
        self.approve = True
        self.calls = []
        self.mail = {}
        self.delivered = threading.Event()

    def send(self, frame):
        pass

    def host_call_sync(self, method, args):
        self.calls.append((method, args))
        if method == "rlm.bash.context":
            return {"notify": True, "directory": self.directory, "active_subagents": 0}
        if method == "sh.start":
            return self.approve
        if method == "rlm.bash.completed":
            self.mail[args["id"]] = args
            self.delivered.set()
            return True
        if method == "rlm.bash.consumed":
            self.mail.pop(args["id"], None)
            return True
        raise AssertionError(method)


class Workspace:
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(contextlib.chdir(self.root))
        self.host = Host(self.root)
        self.rlm = RlmSDK(self.host)
        self.addCleanup(self.rlm.bash.shell.close)


class CellTests(Workspace, unittest.TestCase):
    def test_idle_worker_drains_output_and_announces_only_unconsumed_results(self):
        runtime = PtcRuntime(self.host, str(self.root))
        self.addCleanup(runtime._loop.close)
        self.addCleanup(runtime._sh.close)

        def execute(code):
            report = runtime.execute_turn("cell", code)
            self.assertTrue(report["ok"], report["error"])
            return report["stdout"]

        self.assertEqual(execute('r = await rlm.bash("printf foreground"); print(r.exit_code,r.output)'), "0 foreground\n")
        execute('h = rlm.bash("sleep 0.08; echo tail >&2; exit 11"); print(h.pid)')
        self.assertTrue(self.host.delivered.wait(3))
        message, = self.host.mail.values()
        self.assertEqual((message["exit_code"], message["output_tail"]), (11, "tail\n"))
        self.assertEqual(execute('print(h.poll().exit_code,h.tail())'), "11 tail\n")
        self.assertFalse(self.host.mail)
        self.assertEqual(len([m for m, _ in self.host.calls if m == "rlm.bash.completed"]), 1)

    def test_creating_cell_can_collect_a_fast_job_after_other_work(self):
        runtime = PtcRuntime(self.host, str(self.root))
        self.addCleanup(runtime._loop.close)
        self.addCleanup(runtime._sh.close)
        result = runtime.execute_turn("cell", 'import asyncio\nh = rlm.bash("echo quick")\nawait asyncio.sleep(0.2)\nprint((await h).output)')
        self.assertTrue(result["ok"], result["error"])
        self.assertFalse(self.host.delivered.wait(0.1))


class BashTests(Workspace, unittest.IsolatedAsyncioTestCase):
    async def test_bash_result_and_merged_output_are_repeatable(self):
        h = self.rlm.bash('a=(a b); echo "${a[1]}"; echo err >&2; echo "$GIT_EDITOR"; exit 9')
        with self.assertRaises(TypeError):
            pickle.dumps(h)
        result = await h
        self.assertIsInstance(result, BashResult)
        self.assertFalse(result.running)
        self.assertGreater(result.duration, 0)
        self.assertEqual((result.exit_code, result.output), (9, "b\nerr\ntrue\n"))
        self.assertIs(result, await h)
        self.assertIs(result, h.poll())
        self.assertEqual(h.tail(2), "err\ntrue")
        self.assertEqual(h.output(), result.output)
        gate, = [row for name, row in self.host.calls if name == "sh.start"]
        self.assertEqual(gate, {"cmd": h.command, "cwd": str(self.root), "tty": False})

    async def test_permission_denial_and_invalid_options_have_no_execution_fallback(self):
        self.host.approve = False
        for persistent in (True, False):
            with self.assertRaises(PermissionError):
                self.rlm.bash("touch refused", persistent=persistent)
        self.assertFalse(Path("refused").exists())
        self.assertFalse(Path(self.host.directory).exists())
        with self.assertRaisesRegex(TypeError, "timeout"):
            self.rlm.bash("touch refused", timeout=2)
        self.host.directory = None
        with self.assertRaisesRegex(RuntimeError, "saved root"):
            self.rlm.bash("touch refused", persistent=True)
        with contextlib.chdir(self.root.parent), self.assertRaises(PermissionError):
            self.rlm.bash("touch refused")
        self.assertEqual(len([m for m, _ in self.host.calls if m == "sh.start"]), 2)

    async def test_bounded_await_live_snapshot_and_tail(self):
        self.assertEqual([yield_seconds(c) for c in (0, 3, 6, 12, 16)], [30, 10, 4, 2, 1])
        h = self.rlm.bash("echo first; sleep 0.4; echo second")
        with patch.dict(os.environ, PYLON_BASH_AWAIT_TIMEOUT_MS="120"):
            snap = await h
        self.assertIsInstance(snap, BashSnapshot)
        self.assertTrue(snap.running)
        self.assertIsNone(snap.exit_code)
        self.assertEqual(snap.output, "first\n")
        final = await snap
        self.assertEqual(final.output, "first\nsecond\n")
        self.assertEqual(snap.tail(1), "second")
        self.assertEqual(snap.exit_code, 0)
        async with asyncio.timeout(3):
            while snap.running:
                await asyncio.sleep(0.02)
        self.assertFalse(snap.running)
        self.assertEqual(snap.output, "first\n")

    async def test_cancel_only_kills_an_owned_await(self):
        owned = self.rlm.bash("sleep 30")
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(owned, 0.08)
        self.assertFalse(owned.running)
        self.assertNotEqual(owned.poll().exit_code, 0)
        background = self.rlm.bash("sleep 30")
        self.assertTrue(background.running)
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(background, 0.08)
        self.assertTrue(background.running)
        background.kill(signal.SIGKILL)
        self.assertNotEqual((await background).exit_code, 0)

    async def test_bounded_buffer_keeps_head_and_tail(self):
        result = await self.rlm.bash('printf HEAD; head -c 2500000 /dev/zero | tr "\\000" x; printf TAIL')
        self.assertTrue(result.output.startswith("HEAD"))
        self.assertIn("bytes omitted", result.output)
        self.assertTrue(result.output.endswith("TAIL"))
        self.assertLess(len(result.output), 2_100_000)

    async def test_foreground_result_freezes_while_background_output_keeps_streaming(self):
        h = self.rlm.bash("""
            trap 'echo cleanup' EXIT
            echo first
            (while ! test -f release; do sleep 0.02; done; echo last >&2) &
            false
        """)
        try:
            result = await asyncio.wait_for(h, 3)
            self.assertEqual((result.exit_code, result.output), (1, "first\n"))
            self.assertTrue(h.running)
            self.assertIs(h.poll(), result)
        finally:
            Path("release").touch()
        async with asyncio.timeout(3):
            while h.running:
                await asyncio.sleep(0.02)
        self.assertEqual(h.output(), "first\nlast\ncleanup\n")
        self.assertEqual(h.tail(1), "cleanup")
        self.assertEqual((await h).output, "first\n")

    async def test_group_remains_stoppable_after_foreground_redirect_and_return(self):
        h = self.rlm.bash("printf hello; sleep 30 & exec >/dev/null; echo hidden")
        result = await asyncio.wait_for(h, 3)
        self.assertEqual((result.exit_code, result.output), (0, "hello"))
        self.assertTrue(h.running)
        h.kill(signal.SIGKILL)
        async with asyncio.timeout(3):
            while h.running:
                await asyncio.sleep(0.02)
        self.assertIs(result, h.poll())

    def launch_from_other_kernel(self, command):
        # Exit immediately, with no Python reader or event loop left alive.
        code = f"""
import sys, os
sys.path.insert(0, {str(PYTHON)!r})
from ptc_worker.sdk.rlm import RlmSDK
class Host:
    def host_call_sync(self, method, args):
        if method == "sh.start": return True
        return {{"notify":True, "directory":{self.host.directory!r}}}
handle = RlmSDK(Host()).bash({command!r}, persistent=True)
print(handle.pid, flush=True)
os._exit(0)
"""
        return int(subprocess.check_output([sys.executable, "-I", "-B", "-c", code], timeout=5))

    async def test_persistent_job_reattaches_after_creator_exits_and_recovers_offline_status_once(self):
        pid = self.launch_from_other_kernel("echo live; sleep 0.8; echo done; exit 7")
        h, = self.rlm.persistent_shells()
        self.assertEqual(h.pid, pid)
        self.assertTrue(h.running)
        self.assertIs(h, self.rlm.persistent_shells()[0])
        with self.assertRaises(TimeoutError):
            await asyncio.wait_for(h, 0.06)
        self.assertTrue(h.running)
        result = await asyncio.wait_for(h, 4)
        self.assertEqual((result.exit_code, result.output), (7, "live\ndone\n"))
        self.assertEqual(RlmSDK(self.host).persistent_shells(), [])
        pid = self.launch_from_other_kernel("sleep 0.2; echo offline; exit 3")
        await asyncio.sleep(0.55)
        restored, = RlmSDK(self.host).persistent_shells()
        self.assertEqual(restored.pid, pid)
        self.assertEqual((await restored).exit_code, 3)
        self.assertEqual(restored.output(), "offline\n")
        self.assertEqual(RlmSDK(self.host).persistent_shells(), [])

    async def test_persistent_background_process_and_kill(self):
        h = self.rlm.bash("echo foreground; (sleep 0.2; echo background) &", persistent=True)
        self.assertEqual((await h).output, "foreground\nbackground\n")
        h = self.rlm.bash("sleep 30", persistent=True)
        h.kill(signal.SIGKILL)
        self.assertEqual((await asyncio.wait_for(h, 3)).exit_code, -1)
