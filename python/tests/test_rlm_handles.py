import json
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.rlm import RlmSDK


class TestRlmHandles(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.rpc = AsyncMock()
        self.sdk = RlmSDK(self.rpc)
        self.row = {"id": "rlm-2", "name": "review", "session_id": "child", "session_dir": "/tmp/task"}

    async def test_host_bridge_preserves_filters_and_reports_unsupported_spawn_options(self):
        self.rpc.host_call_async.return_value = [
            {"id": "m", "inbox_class": "agent-message", "arrived_at_ms": 7,
             "sender": "auditor", "sender_session_id": "child", "message": "checked"}
        ]
        filters = {"class": "agent-message", "sinceMs": 6, "beforeMs": 9}
        result = await self.sdk.host_request("rlm.inbox.read", filters)
        self.rpc.host_call_async.assert_awaited_once_with("rlm.inbox.read", {
            "inbox_class": "agent-message", "since_ms": 6, "before_ms": 9,
        })
        self.assertEqual(filters["sinceMs"], 6)
        self.assertEqual(result["messages"][0], {
            "id": "m", "class": "agent-message", "arrivedAtMs": 7, "sender": "auditor",
            "text": "checked", "meta": {"sender_session_id": "child"},
        })
        with self.assertRaisesRegex(ValueError, "cwd"):
            await self.sdk.host_request("rlm.run", {"prompt": "check", "kwargs": {"cwd": "/outside"}})
        self.rpc.host_call_async.assert_awaited_once()

    async def test_objects_keep_the_serialized_dictionary(self):
        self.rpc.host_call_async.return_value = self.row
        h = await self.sdk.spawn(prompt="review", name="review", thinking="high", model="responses/test")
        self.assertEqual(h.rlm_child_id, self.row["id"])
        self.assertEqual(h.session_dir, Path(self.row["session_dir"]))
        self.assertEqual(json.loads(json.dumps(h)), self.row)
        self.rpc.host_call_async.return_value = {"delivery": "queued", "session_id": "child", "rlm_child_id": "rlm-2"}
        receipt = await self.sdk.send(h, "next")
        self.rpc.host_call_async.assert_awaited_with("rlm.send", {"target": "rlm-2", "message": "next"})
        self.assertEqual(receipt.rlm_child_id, h.id)
        self.assertEqual(receipt, {"delivery": "queued", "session_id": "child"})
        self.rpc.host_call_async.return_value = {"delivery": "inbox", "session_id": "root"}
        self.assertIsNone((await self.sdk.send("parent", "info")).rlm_child_id)

    async def test_terminal_status_preserves_wire_spelling_and_real_price(self):
        for status, expected in (("failed", "error"), ("killed", "cancelled")):
            wire = dict(self.row, status=status, settled=True, result="reason", cost_usd=0.007)
            self.rpc.host_call_async.return_value = [wire]
            [result] = await self.sdk.collect(self.row)
            self.assertEqual(result.status, expected)
            self.assertEqual(result["status"], status)
            self.assertIsNone(result.answer_text)
            self.assertEqual(result.error, "reason")
            self.assertEqual(result.cost_usd, 0.007)
            self.assertEqual(result, wire)

    async def test_explicit_all_includes_passive_selectors_but_empty_positional_stays_empty(self):
        dormant = {"id": "rlm-2", "rlm_child_id": "rlm-2", "active_session_id": None}
        for selection in (None, []):
            self.rpc.host_call_async.side_effect = [{"subagents": [dormant]}, [dict(self.row, status="done")]]
            [result] = await self.sdk.collect(targets=selection)
            self.rpc.host_call_async.assert_awaited_with("rlm.collect", {"task_ids": ["rlm-2"], "timeout_ms": 0})
            self.assertEqual(result.rlm_child_id, "rlm-2")
        self.rpc.host_call_async.side_effect = [[]]
        self.assertEqual(await self.sdk.collect([]), [])
        self.rpc.host_call_async.assert_awaited_with("rlm.collect", {"task_ids": [], "timeout_ms": 0})

    async def test_reject_invalid_selectors_before_any_admission(self):
        for invalid in ({"model": 7}, {"model": " "}, {"thinking": False}, {"subagent_effort": ""}):
            with self.assertRaises((TypeError, ValueError)):
                await self.sdk.spawn("task", **invalid)
            with self.assertRaises((TypeError, ValueError)):
                await self.sdk.spawn_many([dict(prompt="first", name="a"), dict(prompt="second", name="b", **invalid)])
        with self.assertRaises(TypeError):
            await self.sdk.spawn("task", prompt="other")
        self.rpc.host_call_async.assert_not_awaited()
