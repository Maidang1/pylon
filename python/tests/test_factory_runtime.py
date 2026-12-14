"""Run stored and inline graphs through the same restore and progress boundary as a real driver."""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.rlm import RlmSDK
from ptc_worker.sdk.factory_machine import MachineError
from ptc_worker.sdk.factory_runtime import snapshot


def clone(value):
    return json.loads(json.dumps(value))


class Host:
    def __init__(self):
        self.specs, self.restore, self.handle = {}, {}, {}
        self.events, self.prompts, self.polls = [], [], []
        self.documents = None
        self.approved = True

    def host_call_sync(self, method, args):
        assert method == "rlm.factory.control"
        action, ref = args["action"], args.get("id")
        if action == "spec_get":
            return clone(self.specs.get(ref))
        if action == "spec_list":
            return clone(list(self.specs.values()))
        if action == "spec_delete":
            return self.specs.pop(ref, None) is not None
        assert action in ("spec_create", "spec_update")
        self.specs[ref] = clone(args["entry"])
        return clone(self.specs[ref])

    async def host_call_async(self, method, args):
        args = clone(args)
        if method == "rlm.factory.control":
            if args["action"] == "start":
                self.restore = {"spec": args["spec"], "params": None}
                self.handle = {"state": "running", "spec_id": args["path"], "run_id": "a" * 32,
                               "attempt": 1, "machine": args["machine"], "name": args["name"]}
            if args["action"] == "stop":
                self.handle.update(state="stopping", reason=args.get("reason"))
            return {"runs": [clone(self.polls.pop(0) if self.polls else self.handle)]}
        if method == "rlm.factory.restore":
            return clone(self.restore)
        if method == "rlm.factory.progress":
            if "documents" in args:
                self.documents = args["documents"]
            self.restore.update(checkpoint=args["checkpoint"], fingerprint=args["fingerprint"])
            self.handle.update(machine=args["machine"], report=args["report"], elapsed_ms=args["elapsed_ms"])
            for event in args["events"]:
                self.events.append({"seq": len(self.events) + 1, **event})
        elif method == "rlm.factory.report":
            self.handle.update(state=args["report"]["status"], report=args["report"], events=self.events)
        elif method == "sh.start":
            return self.approved
        elif method == "rlm.spawn":
            self.prompts.append(args["task"])
            return {"id": str(len(self.prompts)), "session_id": args["name"]}
        elif method == "rlm.collect":
            return [{"id": i, "status": "done", "ok": True, "result": "OK " + i} for i in args["task_ids"]]
        else:
            raise AssertionError(method)


def agent(sid, **kwargs):
    return {"id": sid, "subagent": {"prompt": "test " + sid}, **kwargs}


class RuntimeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="runtime-graph-")
        self.addCleanup(temp.cleanup)
        self.workspace = Path(temp.name).resolve()
        self.host = Host()
        self.rlm = RlmSDK(self.host)

    async def drive(self):
        await self.rlm.factory._run_cli({"run_id": self.host.handle["run_id"], "path": self.host.handle["spec_id"],
                                        "workspace": str(self.workspace)})

    async def test_registered_dag_snapshot_and_later_update_are_independent(self):
        dag = {"nodes": [agent("plan"), agent("review"), agent("finish", depends_on=["plan", "review"])]}
        entry = self.rlm.harness.create_factory("Check", "summary", id="check", dag=dag)
        dag["nodes"].clear()
        self.assertEqual(entry.id, self.rlm.harness.list("factory")[0].id)
        graph = await self.rlm.factory.graph("check")
        self.assertIsNone(graph["state"])
        self.assertEqual(graph["machine"]["transitions"], [{"from": ["plan", "review"], "to": "finish", "on": "settled"}])
        job = await self.rlm.factory.run("check", name="round 1")
        self.assertEqual(job["name"], "round 1")
        self.assertEqual(self.host.prompts, [])
        self.rlm.harness.update_factory("check", "Check", "Changed", dag={"nodes": [agent("other")]})
        self.assertEqual(self.rlm.harness.update_factory("check", "Only title", "Changed").version, 3)
        self.assertEqual((await self.rlm.factory.graph("check"))["machine"]["order"], ["other"])
        self.rlm.harness.delete_factory("check")
        await self.drive()
        self.assertEqual(self.host.prompts, ["test plan", "test review", "test finish"])
        result = await self.rlm.factory.graph(job["run_id"])
        self.assertEqual(result["state"], "done", result)
        self.assertEqual(result["last_fired"][0]["from"], ["plan", "review"])
        self.assertEqual(result["usage"]["spawns"], 3)
        self.assertEqual((await self.rlm.factory.graph())["runs"][0]["machine"]["order"], ["plan", "review", "finish"])
        self.assertNotIn("new_events", self.host.restore["checkpoint"])

    async def test_independent_joins_resume_at_transition_limit_without_replaying_a_generation(self):
        groups = [["a", "b"], ["b", "c"], ["a", "b"]]
        spec = {
            "run": {"max_transitions": 1},
            "states": [agent(s, entry=True) for s in "abc"] + [agent("end", max_entries=3)],
            "transitions": [{"from": group, "to": "end"} for group in groups],
        }
        self.rlm.factory.register("joins", machine=spec)
        plan = self.rlm.factory.validate("joins")
        self.assertEqual(plan["join_groups"], {"end": groups})
        self.assertEqual(plan["dependencies"]["end"], ["a", "b", "c"])
        graph = await self.rlm.factory.graph("joins")
        self.assertEqual([t["from"] for t in graph["machine"]["transitions"]], groups)
        await self.rlm.factory.run("joins")
        await self.drive()
        self.assertEqual(self.host.handle["state"], "budget_exceeded")
        self.assertEqual(self.host.prompts.count("test end"), 1)
        await self.drive()
        self.assertEqual(self.host.handle["state"], "done")
        report = self.host.handle["report"]
        self.assertEqual((report["transitions"], report["children"]), (3, 6))
        self.assertEqual(self.host.prompts.count("test end"), 3)
        self.assertNotIn("blocked", report["states"]["end"])
        self.assertEqual([e["from"] for e in self.host.events if e["kind"] == "transition_fired"], groups)

    async def test_join_waits_only_for_its_members_and_shares_entry_limit_with_plain_edges(self):
        spec = {
            "states": [agent("a", entry=True), agent("b", entry=True), agent("unused"),
                       agent("end", max_entries=2)],
            "transitions": [{"from": source, "to": "end"} for source in
                            ("a", ["a", "unused"], ["a", "b"], ["a", "b"])],
        }
        await self.rlm.factory.run_machine(spec)
        await self.drive()
        report = self.host.handle["report"]
        self.assertEqual(report["status"], "done")
        self.assertEqual(report["states"]["unused"]["status"], "skipped")
        self.assertEqual(report["states"]["end"]["blocked"], 1)
        self.assertEqual([e["from"] for e in self.host.events if e["kind"] == "transition_fired"],
                         ["a", ["a", "b"]])

    async def test_dynamic_python_guard_feedback_checkpoint_and_foreach(self):
        file = self.workspace / "steps.py"
        file.write_text('def choose(inputs):\n    n = (inputs["previous"] or 0) + 1\n    return {"n": n, "items": [n, n+1]}\n')
        spec = {"run": {"max_children": 1, "max_parallel": 1}, "states": [
            {"id": "loop", "entry": True, "max_entries": 2, "python": {"import": "steps", "callable": "choose"},
             "inputs": [{"name": "previous", "type": "json", "from": "loop.n", "optional": True}],
             "outputs": [{"name": "n", "type": "json"}, {"name": "items", "type": "json"}]},
            {"id": "review", "subagent": {"prompt": "Review {item}"},
             "inputs": [{"name": "item", "type": "json", "from": "loop.items"}], "foreach": {"over": "item", "max": 3}},
        ], "transitions": [{"from": "loop", "to": to, "when": {"output": "n", "op": "eq", "value": n}}
                           for n, to in [(1, "loop"), (2, "review")]]}
        with patch("pathlib.Path.cwd", return_value=self.workspace):
            job = await self.rlm.factory.run_machine(spec)
        await self.drive()
        self.assertEqual(self.host.handle["state"], "budget_exceeded", self.host.handle)
        self.assertEqual({row["path"]: row["text"] for row in self.host.documents["files"]}, {
            "MACHINE.md · loop": "Runs steps.py:choose in the workspace.",
            "MACHINE.md · review": "Review {item}",
        })
        self.assertEqual(self.host.prompts, ["Review 2"])
        await self.drive()
        view = await self.rlm.factory.status(job["run_id"])
        self.assertEqual(view["state"], "done")
        self.assertEqual(self.host.prompts, ["Review 2", "Review 3"])
        self.assertEqual([e["when"]["value"] for e in view["last_fired"]], [2, 1])
        self.assertEqual([e["instance"] for e in view["events"] if e["kind"] == "spawned"], [0, 1])
        self.assertEqual(sum(e["kind"] == "python_started" for e in view["events"]), 2)
        compact = await self.rlm.factory.graph(job["run_id"], compact=True)
        self.assertNotIn("outputs", compact["report"]["states"]["loop"]["history"][0])
        self.assertNotIn("answer_captured", [e["kind"] for e in compact["events"]])
        file.write_text(file.read_text() + "\n# modified\n")
        await self.drive()
        self.assertIn("machine changed", self.host.handle["report"]["reason"])

    async def test_invalid_registrations_and_bound_params_refused_before_launch(self):
        for kwargs in [
            {}, {"dag": {"nodes": [agent("one")]}, "machine": {}},
            {"dag": {"nodes": [agent("root"), agent("a", depends_on=["b"]), agent("b", depends_on=["a"])]}},
            {"machine": {"states": [agent("x", entry=True)], "transitions": [{"from": "x", "to": "absent"}]}},
            {"machine": {"states": [agent("x", entry=True)], "params": {"bad": float("nan")}}},
        ]:
            with self.subTest(kwargs=kwargs), self.assertRaises(MachineError):
                self.rlm.factory.register("bad", **kwargs)
        self.assertFalse(self.host.specs)
        self.rlm.factory.register("ok", dag={"nodes": [agent("x")]})
        with self.assertRaisesRegex(MachineError, "bound"):
            await self.rlm.factory.run("ok", params={})
        self.assertFalse(self.host.handle)

    async def test_watch_observes_shape_not_delivered_events_and_interrupt_supplies_reason(self):
        job = await self.rlm.factory.run({"nodes": [agent("check")]})
        self.host.polls = [job, {**job, "revision": 2}, {**job, "state": "done"}]
        with patch("asyncio.sleep"):
            result = await self.rlm.factory.watch(job["run_id"], timeout=1)
        self.assertTrue(result["changed"])
        self.assertEqual(result["state"], "done")
        self.assertFalse((await self.rlm.factory.watch(job["run_id"], timeout=0))["changed"])
        self.assertEqual((await self.rlm.factory.interrupt(job["run_id"], "operator hold"))["reason"], "operator hold")
        with self.assertRaises(ValueError):
            await self.rlm.factory.watch(job["run_id"], timeout=-1)

    def test_compact_window_trims_before_filtering(self):
        events = [{"seq": i, "kind": "answer_captured" if i % 2 else "settled"} for i in range(1, 201)]
        result = snapshot({"state": "done", "events": events}, compact=True)
        self.assertEqual([event["seq"] for event in result["events"]], list(range(162, 201, 2)))
