import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.rlm import RlmSDK


class TestRlmFanIn(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc = AsyncMock()
        self.sdk = RlmSDK(self.rpc)
        self.specs = [{"name": f"w{i}", "prompt": f"task {i}"} for i in range(6)]

    async def test_collect_keeps_default_wire_shape_and_accepts_handles(self):
        await self.sdk.collect()
        self.rpc.host_call_async.assert_awaited_once_with("rlm.collect", {"task_ids": None, "timeout_ms": 0})
        await self.sdk.collect([{"id": "a"}, "b"], timeout_ms=150, wait_any=True)
        self.rpc.host_call_async.assert_awaited_with(
            "rlm.collect", {"task_ids": ["a", "b"], "timeout_ms": 150, "wait_any": True}
        )
        for bad in (1, None, "yes"):
            with self.assertRaisesRegex(TypeError, "wait_any"):
                await self.sdk.collect(wait_any=bad)
        self.assertEqual(self.rpc.host_call_async.await_count, 2)

    async def test_preflight_rejects_the_whole_batch_before_admission(self):
        for limit in (False, True, -1, 0, 2.5, "2"):
            with self.assertRaisesRegex(TypeError, "max_concurrency"):
                await self.sdk.spawn_many(self.specs, max_concurrency=limit)
        for bad in ([], "task", {}, [1], [{"name": "a"}], [{"prompt": "a"}]):
            with self.assertRaises((TypeError, ValueError)):
                await self.sdk.spawn_many(bad)
        for invalid in ({"name": " "}, {"task": "both"}, {"prompt": 3}, {"model": 42},
                        {"background": False}, {"owned_paths": "src"}, {"constraints": [1]}):
            with self.assertRaisesRegex(TypeError, r"specs\[1\]"):
                await self.sdk.spawn_many([self.specs[0], self.specs[1] | invalid], max_concurrency=1)
        with self.assertRaisesRegex(ValueError, "duplicates"):
            await self.sdk.spawn_many([self.specs[0], {"task": "abc", "name": " w0 "}])
        self.rpc.host_call_async.assert_not_awaited()

    async def test_bounded_requests_return_handles_in_spec_order(self):
        active = peak = 0
        release_first = asyncio.Event()

        async def host(tool, args):
            nonlocal active, peak
            self.assertEqual(tool, "rlm.spawn")
            self.assertTrue(args["background"])
            active += 1
            peak = max(peak, active)
            if args["name"] == "w0":
                await release_first.wait()
            else:
                await asyncio.sleep(0)
                release_first.set()
            active -= 1
            return {"id": args["name"]}

        self.rpc.host_call_async.side_effect = host
        self.specs[1] = {"name": "w1", "task": "second", "model": "mock", "owned_paths": [], "verify": "true"}
        async with asyncio.timeout(2):
            handles = await self.sdk.spawn_many(self.specs, max_concurrency=2)
        self.assertEqual(peak, 2)
        self.assertEqual([h["id"] for h in handles], [s["name"] for s in self.specs])
        self.rpc.host_call_async.assert_any_await("rlm.spawn", {**self.specs[1], "background": True})

    async def test_failure_cancels_in_flight_request_and_stops_queued_requests(self):
        cancelled = []

        async def host(tool, args):
            if args["name"] == "w1":
                raise RuntimeError("admission failed")
            try:
                await asyncio.Future()
            finally:
                cancelled.append(args["name"])

        self.rpc.host_call_async.side_effect = host
        with self.assertRaisesRegex(RuntimeError, "admission failed"):
            await self.sdk.spawn_many(self.specs, max_concurrency=2)
        self.assertEqual(cancelled, ["w0"])
        self.assertEqual(self.rpc.host_call_async.await_count, 2)

    async def test_caller_cancellation_drains_workers(self):
        started = asyncio.Event()
        finished = []

        async def host(tool, args):
            started.set()
            try:
                await asyncio.Future()
            finally:
                finished.append(args["name"])

        self.rpc.host_call_async.side_effect = host
        submitting = asyncio.create_task(self.sdk.spawn_many(self.specs, max_concurrency=1))
        await started.wait()
        submitting.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await submitting
        self.assertEqual(finished, ["w0"])
        self.assertEqual(self.rpc.host_call_async.await_count, 1)
