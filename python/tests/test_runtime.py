from __future__ import annotations

import io
import json
import os
import signal
import sys
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))

from ptc_worker.rpc import RpcTransport
from ptc_worker.runtime import MAX_STREAM_BYTES, PtcRuntime


class MemoryStream:
    def __init__(self) -> None:
        self.messages: list[dict] = []
        self._lock = threading.Lock()

    def write(self, data: str) -> int:
        for line in data.splitlines():
            line = line.strip()
            if line:
                with self._lock:
                    self.messages.append(json.loads(line))
        return len(data)

    def flush(self) -> None:
        pass


class TestPtcRuntime(unittest.TestCase):
    def make_runtime(self) -> tuple[PtcRuntime, MemoryStream]:
        out = MemoryStream()
        rpc = RpcTransport(proto_in=io.StringIO(""), proto_out=out)
        rt = PtcRuntime(rpc=rpc)
        self.addCleanup(rt._loop.close)
        return rt, out

    def test_persistent_variables_and_inspect_vars(self) -> None:
        rt, _ = self.make_runtime()
        res1 = rt.execute_turn("t1", "items = [1, 2, 3]\ntotal = sum(items)")
        self.assertTrue(res1["ok"])
        res2 = rt.execute_turn("t2", "items.append(4)\nprint(total + items[-1])")
        self.assertTrue(res2["ok"])
        names = {v["name"]: v for v in res2["vars"]}
        self.assertIn("items", names)
        self.assertIn("total", names)
        self.assertEqual(names["items"]["size"], "4 items")

    def test_top_level_await(self) -> None:
        rt, out = self.make_runtime()
        res = rt.execute_turn(
            "t_await",
            "import asyncio\nawait asyncio.sleep(0.01)\nawaited_val = 42\nprint('ok', awaited_val)",
        )
        self.assertTrue(res["ok"])
        stream_text = "".join(m["chunk"] for m in out.messages if m["type"] == "stream")
        self.assertIn("ok 42", stream_text)

    def test_stdout_truncation_preserves_overflow(self) -> None:
        rt, out = self.make_runtime()
        big_len = MAX_STREAM_BYTES + 2048
        res = rt.execute_turn("t_big", f"print('x' * {big_len})")
        self.assertTrue(res["ok"])
        self.assertTrue(res["truncated"])
        self.assertGreater(len(rt.namespace["_last_overflow_output"]), MAX_STREAM_BYTES)
        stream_text = "".join(m["chunk"] for m in out.messages if m["type"] == "stream")
        self.assertIn("truncated at 16KB", stream_text)
        self.assertLessEqual(len(res["stdout"]), MAX_STREAM_BYTES)

    def test_traceback_preserves_existing_vars(self) -> None:
        rt, _ = self.make_runtime()
        res1 = rt.execute_turn("t1", "sse_handlers = {'a': 1}")
        self.assertTrue(res1["ok"])
        res2 = rt.execute_turn("t2", "sse_handlers['missing']")
        self.assertFalse(res2["ok"])
        self.assertIn("KeyError", res2["error"])
        names = {v["name"] for v in res2["vars"]}
        self.assertIn("sse_handlers", names)

    def test_host_call_roundtrip(self) -> None:
        out = MemoryStream()
        rpc = RpcTransport(proto_in=io.StringIO(""), proto_out=out)
        rt = PtcRuntime(rpc=rpc)

        def responder() -> None:
            while True:
                with out._lock:
                    calls = [m for m in out.messages if m.get("type") == "host_call"]
                if calls:
                    req = calls[0]
                    with rpc._pending_lock:
                        fut = rpc._pending.pop(req["id"], None)
                    if fut is not None and not fut.done():
                        fut.set_result("mocked-file-content")
                    break

        t = threading.Thread(target=responder, daemon=True)
        t.start()
        res = rt.execute_turn("t_host", "content = fs.read('zig/responses.zig')\nprint(content)")
        self.assertTrue(res["ok"])
        self.assertEqual(rt.namespace["content"], "mocked-file-content")

    def test_last_expression_is_echoed_and_stdout_returned(self) -> None:
        rt, _ = self.make_runtime()
        res = rt.execute_turn("t_echo", "x = 20\nprint('side')\nx * 2 + 2")
        self.assertTrue(res["ok"])
        self.assertEqual(res["stdout"], "side\n42\n")
        self.assertEqual(rt.namespace["_"], 42)
        res2 = rt.execute_turn("t_none", "None")
        self.assertEqual(res2["stdout"], "")

    def test_traceback_not_duplicated_into_stderr(self) -> None:
        rt, _ = self.make_runtime()
        res = rt.execute_turn("t_err", "import sys\nprint('warn', file=sys.stderr)\n1/0")
        self.assertFalse(res["ok"])
        self.assertEqual(res["stderr"], "warn\n")
        self.assertIn("ZeroDivisionError", res["error"])
        self.assertIn('File "<ptc>"', res["error"])
        self.assertNotIn("runtime.py", res["error"])

    def test_inspect_vars_never_calls_user_repr(self) -> None:
        rt, _ = self.make_runtime()
        res = rt.execute_turn(
            "t_repr",
            "calls = []\nclass Bomb:\n    def __repr__(self):\n        calls.append(1)\n        raise RuntimeError('boom')\n    def __len__(self):\n        calls.append(1)\n        return 1\nb = Bomb()",
        )
        self.assertTrue(res["ok"])
        names = {v["name"]: v for v in res["vars"]}
        self.assertIn("Bomb object", names["b"]["preview"])
        self.assertEqual(rt.namespace["calls"], [])

    def test_inspect_vars_never_calls_repr_of_container_elements(self) -> None:
        rt, _ = self.make_runtime()
        res = rt.execute_turn(
            "t_repr_nested",
            "calls = []\nclass Bomb:\n    def __repr__(self):\n        calls.append('repr')\n        return 'B'\n    def __lt__(self, other):\n        calls.append('lt')\n        return True\n    def __hash__(self):\n        return 1\nitems = [Bomb(), 2]\nkeys = {Bomb(): 1, Bomb(): 2}",
        )
        self.assertTrue(res["ok"])
        names = {v["name"]: v for v in res["vars"]}
        self.assertIn("Bomb object", names["items"]["preview"])
        self.assertIn("Bomb object", names["keys"]["preview"])
        self.assertEqual(rt.namespace["calls"], [])

    def test_interrupt_frame_before_exec_skips_the_cell(self) -> None:
        rt, _ = self.make_runtime()
        # The daemon's SIGINT is ignored while idle; the follow-up frame must
        # still cancel the queued cell.
        rt.enqueue_command({"type": "interrupt", "id": "t_skip"})
        res = rt.execute_turn("t_skip", "ran = True")
        self.assertFalse(res["ok"])
        self.assertIn("interrupted", res["error"])
        self.assertNotIn("ran", rt.namespace)
        res2 = rt.execute_turn("t_next", "1 + 1")
        self.assertTrue(res2["ok"])
        self.assertEqual(res2["stdout"], "2\n")

    def test_sigint_interrupts_cpu_bound_cell_and_keeps_state(self) -> None:
        rt, _ = self.make_runtime()
        rt.install_signal_handler()
        try:
            rt.execute_turn("t_pre", "kept = 7")
            timer = threading.Timer(0.3, lambda: os.kill(os.getpid(), signal.SIGINT))
            timer.start()
            res = rt.execute_turn("t_loop", "n = 0\nwhile True:\n    n += 1")
            timer.join()
            self.assertFalse(res["ok"])
            self.assertIn("interrupted", res["error"])
            self.assertEqual(rt.namespace["kept"], 7)
            res2 = rt.execute_turn("t_after", "kept + 1")
            self.assertTrue(res2["ok"])
            self.assertEqual(res2["stdout"], "8\n")
        finally:
            signal.signal(signal.SIGINT, signal.default_int_handler)

    def test_sigint_cancels_pending_sync_host_call(self) -> None:
        rt, out = self.make_runtime()
        rt.install_signal_handler()
        try:
            timer = threading.Timer(0.3, lambda: os.kill(os.getpid(), signal.SIGINT))
            timer.start()
            res = rt.execute_turn("t_wait", "sh.run('sleep 100')")
            timer.join()
            self.assertFalse(res["ok"])
            call = next(m for m in out.messages if m.get("type") == "host_call")
            cancels = [m for m in out.messages if m.get("type") == "host_cancel"]
            self.assertEqual([c["id"] for c in cancels], [call["id"]])
        finally:
            signal.signal(signal.SIGINT, signal.default_int_handler)


if __name__ == "__main__":
    unittest.main()
