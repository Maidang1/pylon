from __future__ import annotations

import asyncio
import importlib.util
import json
import os
import shlex
import signal
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))

from ptc_worker.rpc import HostCallError
from ptc_worker.sdk.sh import ShSDK
from ptc_worker.state import restore_namespace, snapshot_namespace


def python_command(code: str) -> str:
    return "exec " + shlex.join([sys.executable, "-I", "-u", "-c", code])


class TerminalTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.workspace = Path(tmp.name)
        self.rpc = AsyncMock()
        self.rpc.host_call_async.return_value = True
        self.sh = ShSDK(self.rpc, tmp.name)
        self.addCleanup(self.sh.close)

    async def assert_stopped(self, pid):
        for _ in range(100):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            await asyncio.sleep(0.01)
        self.fail(f"process {pid} survived termination")

    async def test_requires_host_approval_and_workspace_cwd(self):
        target = self.workspace / "denied"
        self.rpc.host_call_async.side_effect = HostCallError("blocked")
        with self.assertRaisesRegex(HostCallError, "blocked"):
            await self.sh.start("touch denied", tty=False)
        self.rpc.host_call_async.assert_awaited_once_with(
            "sh.start", {"cmd": "touch denied", "cwd": None, "tty": False},
        )
        self.rpc.host_call_async.side_effect = None
        self.rpc.host_call_async.return_value = False
        with self.assertRaises(PermissionError):
            await self.sh.start("touch denied")
        self.rpc.host_call_async.return_value = True
        (self.workspace / "outside").symlink_to(self.workspace.parent)
        with self.assertRaises(PermissionError):
            await self.sh.start("pwd", cwd="outside")
        with self.assertRaises(TypeError):
            await self.sh.start("touch denied", escalate=True)
        self.assertFalse(target.exists())

    async def test_real_controlling_pty_echo_and_line_discipline(self):
        proc = await self.sh.start(python_command(
            "import os; assert all(os.isatty(i) for i in range(3)); "
            "assert os.tcgetpgrp(0) == os.getpgrp(); "
            "assert os.get_terminal_size().columns > 0; print('got', input('prompt> '))"
        ))
        self.assertEqual(await proc.read(timeout=3), "prompt> ")
        self.assertEqual(await proc.write("猫\n"), 4)
        self.assertEqual(await proc.wait(timeout=3), 0)
        self.assertEqual(await proc.read(), "猫\r\ngot 猫\r\n")
        self.assertTrue(proc.eof)
        self.assertEqual(await proc.read(), "")
        with self.assertRaises(BrokenPipeError):
            await proc.write("more")

    async def test_pipes_incremental_unicode_cwd_and_merged_stderr(self):
        (self.workspace / "subdir").mkdir()
        proc = await self.sh.start(python_command(
            "import os; assert not any(os.isatty(i) for i in range(3)); "
            "assert os.path.basename(os.getcwd()) == 'subdir'; "
            "os.write(1, b'hi\\xe7'); line = input(); os.write(2, b'\\x8c\\xab'); "
            "print(line); raise SystemExit(7)"
        ), cwd="subdir", tty=False)
        self.assertEqual(await proc.read(timeout=3), "hi")
        self.assertEqual(await proc.read(timeout=0), "")
        with self.assertRaises(TimeoutError):
            await proc.wait(timeout=0.03)
        self.assertIsNone(proc.returncode)
        await proc.write(b"hello\n")
        self.assertEqual(await proc.wait(timeout=3), 7)
        self.assertEqual(await proc.read(max_chars=1), "猫")
        self.assertEqual(await proc.read(), "hello\n")
        self.assertEqual(await proc.terminate(), 7)
        self.assertTrue(proc.eof)

    async def test_output_is_drained_and_bounded_without_reading(self):
        proc = await self.sh.start(python_command("print('x' * 1200000 + 'end')"), tty=False)
        self.assertEqual(await proc.wait(timeout=5), 0)
        out = await proc.read(max_chars=2_000_000)
        self.assertIn("dropped", out)
        self.assertLess(len(out), 1_100_000)
        self.assertTrue(out.endswith("end\n"))

    async def test_timeout_cancel_and_group_cleanup(self):
        for tty in (True, False):
            with self.subTest(tty=tty):
                proc = await self.sh.start("trap '' TERM; sleep 30 & echo $!; exec sleep 30", tty=tty)
                child = int(await proc.read(timeout=3))
                with self.assertRaises(TimeoutError):
                    await asyncio.wait_for(proc.read(timeout=5), 0.05)
                if not tty:
                    with self.assertRaises(TimeoutError):
                        await proc.write(b"x" * 1_000_000, timeout=0.05)
                self.assertEqual(await proc.terminate(), -signal.SIGKILL)
                self.assertEqual(await proc.wait(timeout=0), -signal.SIGKILL)
                await self.assert_stopped(child)

    async def test_shell_exit_collects_tail_and_stops_background_job(self):
        for tty in (True, False):
            with self.subTest(tty=tty):
                proc = await self.sh.start("sleep 30 & echo $!; exit 5", tty=tty)
                self.assertEqual(await proc.wait(timeout=3), 5)
                await self.assert_stopped(int(await proc.read()))

    async def test_kernel_close_stops_all_groups_with_one_grace_period(self):
        procs = [await self.sh.start("trap '' TERM; echo ready; exec sleep 30", tty=t)
                 for t in (True, False, True)]
        for proc in procs:
            self.assertIn("ready", await proc.read(timeout=3))
        start = time.monotonic()
        await asyncio.to_thread(self.sh.close)
        self.assertLess(time.monotonic() - start, 1.5)
        for proc in procs:
            self.assertIsNotNone(proc.returncode)
            with self.assertRaises(ProcessLookupError):
                os.killpg(proc.pid, 0)

    async def test_real_worker_across_cells_then_shutdown_and_forced_stop(self):
        for forced in (False, True):
            with self.subTest(forced=forced):
                worker = await asyncio.create_subprocess_exec(
                    sys.executable, "-u", str(ROOT / "python/ptc_worker/runtime.py"),
                    cwd=self.workspace, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
                )

                def send(**frame):
                    worker.stdin.write((json.dumps(frame) + "\n").encode())

                async def receive():
                    return json.loads(await asyncio.wait_for(worker.stdout.readline(), 5))

                try:
                    self.assertEqual((await receive())["type"], "ready")
                    send(type="exec", id="one", code=(
                        "p = await sh.start('printf ready; read line; printf reply-$line; exec sleep 30', tty=False)\n"
                        "assert await p.read(timeout=3) == 'ready'\n"
                        "sh = None"
                    ))
                    call = await receive()
                    self.assertEqual(call["tool"], "sh.start")
                    send(type="host_result", id=call["id"], ok=True, result=True)
                    first = await receive()
                    self.assertTrue(first["ok"], first)
                    send(type="exec", id="two", code=(
                        "await p.write('Pylon\\n')\n"
                        "assert await p.read(timeout=3) == 'reply-Pylon'\n"
                        "p.pid"
                    ))
                    frame = await receive()
                    while frame["type"] == "stream":
                        frame = await receive()
                    self.assertTrue(frame["ok"], frame)
                    pid = int(frame["stdout"])
                    os.kill(pid, 0)
                    if forced:
                        worker.kill()
                    else:
                        send(type="shutdown")
                    worker.stdin.close()
                    await asyncio.wait_for(worker.wait(), 4)
                    await self.assert_stopped(pid)
                finally:
                    if worker.returncode is None:
                        worker.kill()
                        await worker.wait()

    @unittest.skipUnless(importlib.util.find_spec("dill"), "requires dill")
    async def test_snapshot_skips_direct_and_nested_handles(self):
        proc = await self.sh.start("exec cat", tty=False)
        path = str(self.workspace / "state")
        manifest = path + ".json"
        snap = snapshot_namespace({"proc": proc, "nested": [proc], "ok": 42}, set(), path, manifest)
        self.assertTrue(snap["ok"], snap)
        self.assertEqual({s["name"] for s in snap["skipped"]}, {"proc", "nested"})
        self.assertTrue(all("sh.start" in s["reason"] for s in snap["skipped"]))
        restored = {}
        self.assertTrue(restore_namespace(restored, path, manifest)["ok"])
        self.assertEqual(restored, {"ok": 42})
        await proc.write("still live\n")
        self.assertEqual(await proc.read(), "still live\n")
