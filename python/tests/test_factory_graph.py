"""Execute format-1 graphs against a real isolated Python interpreter."""

from __future__ import annotations

import asyncio
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.factory import FactorySDK
from ptc_worker.sdk.factory_machine import MachineError, load_machine
from ptc_worker.sdk.factory_runs import template_documents

HEADER = '''format = 1
name = "graph"
version = 1
description = "Exercise the graph scheduler"
'''

LOOP = '''
[params]
limit = { type = "int", default = 2 }
[types.verdict]
choice = "enum(repeat, finish)"
note = "text?"
[states.decide]
kind = "python"
run = "nodes/select.py:decide"
entry = true
max_entries = 3
inputs = { before = "decide.count?" }
outputs = { count = "int", result = "verdict" }
route = { on = "result.choice", repeat = "decide", finish = "finish" }
[states.finish]
agent = { prompt = "agent.md" }
inputs = { count = "decide.count" }
'''

DECIDE = '''import sys
from helper import increment
async def decide(inputs):
    assert sys.flags.isolated
    print("diagnostic")
    n = increment(inputs["before"] or 0)
    choice = "repeat" if n < inputs["limit"] else "finish"
    return {"count": n, "result": {"choice": choice}}
'''

FAN = '''
[states.start]
entry = true
kind = "python"
run = "nodes/work.py:start"
outputs = { values = "list[int]" }
next = ["double", "audit"]
[states.double]
agent = { prompt = "agent.md" }
inputs = { value = "start.values" }
outputs = { doubled = "int" }
foreach = { over = "value", max = 3 }
retries = 1
next = "total"
[states.audit]
kind = "python"
run = "nodes/work.py:audit"
outputs = { ok = "bool" }
next = "total"
[states.total]
kind = "python"
run = "nodes/work.py:total"
join = ["double", "audit"]
inputs = { numbers = "double.doubled", ok = "audit.ok" }
outputs = { sum = "int", done = "bool" }
route = { on = "done", true = "good", false = "bad" }
[states.good]
agent = { prompt = "agent.md" }
inputs = { total = "total.sum" }
[states.bad]
agent = { prompt = "agent.md" }
'''

WORK = '''def start(inputs):
    return {"values": [3, 5, 7]}
def audit(inputs):
    return {"ok": True}
def total(inputs):
    assert inputs["numbers"] == [6, 10, 14]
    return {"sum": sum(inputs["numbers"]), "done": inputs["ok"]}
'''


class Host:
    def __init__(self):
        self.allow = True
        self.approvals = []
        self.calls = []
        self.outputs = {}
        self.fail_first = False
        self.snapshots = []
        self.reports = []
        self.restore = {}

    async def host_call_async(self, tool, args):
        if tool == "sh.start":
            self.approvals.append(args)
            return self.allow
        if tool == "rlm.factory.outputs":
            return self.outputs[args["id"]]
        if tool == "rlm.factory.restore":
            return self.restore
        if tool == "rlm.factory.progress":
            self.snapshots.append(json.loads(json.dumps(args)))
        elif tool == "rlm.factory.report":
            self.reports.append(args["report"])
        else:
            raise AssertionError(tool)

    async def spawn(self, prompt, *, name, _factory_context):
        task = f"task-{len(self.calls)}"
        inputs = _factory_context["inputs"]
        self.calls.append((name, inputs))
        if "value" in inputs:
            self.outputs[task] = {"doubled": inputs["value"] * 2}
        return {"id": task, "session_id": f"child-{task}"}

    async def collect(self, ids, timeout_ms, wait_any):
        await asyncio.sleep(0)
        results = []
        for task in reversed(ids):
            failed = self.fail_first and task == "task-0"
            results.append({"id": task, "ok": not failed, "status": "failed" if failed else "done", "result": task})
        return results


class TestFactoryGraph(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="factory graph ' ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.nodes = self.root / "nodes"
        self.nodes.mkdir()
        (self.root / "agent.md").write_text("Work.")
        (self.nodes / "select.py").write_text(DECIDE)
        (self.nodes / "helper.py").write_text("def increment(x): return x + 1")
        (self.nodes / "work.py").write_text(WORK)
        self.host = Host()
        self.sdk = FactorySDK(self.host, self.host)

    def machine(self, body):
        (self.root / "machine.toml").write_text(HEADER + body)
        return load_machine(self.root)

    async def test_async_python_record_route_loop_and_max_entries(self):
        self.machine(LOOP)
        plan = self.sdk.validate(self.root)
        self.assertEqual(plan["routes"]["decide"]["on"], "result.choice")
        self.assertFalse(self.host.approvals)
        report = await self.sdk.run(self.root)
        self.assertEqual((report["status"], report["children"], report["transitions"]), ("done", 1, 2), report)
        self.assertEqual(self.host.calls, [("finish", {"limit": 2, "count": 2})])
        row = report["states"]["decide"]
        self.assertEqual(row["history"][0]["outputs"]["count"], 1)
        self.assertEqual(row["outputs"]["result"], {"choice": "finish"})
        self.assertEqual(len(self.host.approvals), 2)
        self.assertTrue(all(" -I " in call["cmd"] and not call["tty"] for call in self.host.approvals))
        capped = await self.sdk.run(self.root, params={"limit": 10})
        self.assertEqual(capped["states"]["finish"]["status"], "skipped")
        self.assertEqual(capped["states"]["decide"]["blocked"], 1)
        self.assertEqual(capped["transitions"], 2)

    async def test_driver_freezes_declared_templates_once_without_exposing_params_or_helpers(self):
        (self.root / "prompts").mkdir()
        (self.root / "prompts/_context.md").write_text("Shared context")
        (self.root / "agent.md").write_text("Check {{count}}")
        self.machine(LOOP)
        await self.sdk._run_cli({"run_id": "inspect", "path": str(self.root)})
        self.assertEqual(self.host.reports[-1]["status"], "done")
        first, *rest = self.host.snapshots
        self.assertTrue(rest)
        self.assertTrue(all("documents" not in item for item in rest))
        self.assertNotIn("templates", first["machine"])
        self.assertNotIn("documents", first["checkpoint"])
        docs = first["documents"]
        self.assertEqual(docs["state_files"], [
            {"state": "decide", "paths": ["nodes/select.py"]},
            {"state": "finish", "paths": ["prompts/_context.md", "agent.md"]},
        ])
        self.assertEqual({f["path"]: f["text"] for f in docs["files"]}, {
            "nodes/select.py": DECIDE, "prompts/_context.md": "Shared context", "agent.md": "Check {{count}}",
        })

    def test_template_snapshots_bound_utf8_and_do_not_follow_replaced_sources(self):
        prompt = self.root / "agent.md"
        prompt.write_text("测" * 50_000)
        machine = self.machine(LOOP)
        prompt.unlink()
        os.mkfifo(prompt)
        docs = template_documents(machine)
        saved = next(row for row in docs["files"] if row["path"] == "agent.md")
        self.assertTrue(saved["truncated"])
        self.assertEqual(saved["text"], "测" * (128 * 1024 // 3))
        with self.assertRaisesRegex(MachineError, "regular file"):
            load_machine(self.root)

    async def test_mixed_typed_join_foreach_retries_and_skipped_branch(self):
        self.machine("[run]\nmax_parallel = 2\nmax_children = 5\n" + FAN)
        self.host.fail_first = True
        run = await self.sdk.run(self.root)
        self.assertEqual((run["status"], run["children"], run["transitions"]), ("done", 5, 4), run)
        self.assertEqual(run["states"]["total"]["outputs"]["sum"], 30)
        self.assertEqual(run["states"]["bad"]["status"], "skipped")
        self.assertEqual(run["states"]["double"]["instances"][0]["attempts"][0]["id"], "task-0")
        self.assertEqual(self.host.calls[-1], ("good", {"total": 30}))
        self.assertEqual([v for _, v in self.host.calls if v.get("value") == 5], [{"value": 5}])

    async def test_python_static_checks_do_not_execute_unapproved_scripts(self):
        marker = self.root / "executed"
        node = self.nodes / "select.py"
        node.write_text(f"open({str(marker)!r}, 'w').close()\n" + DECIDE)
        self.machine(LOOP)
        self.host.allow = False
        result = await self.sdk.run(self.root)
        self.assertIn("not approved", result["reason"])
        self.assertEqual(result["status"], "failed")
        self.assertFalse(marker.exists())
        for old, new, error in [
            ("nodes/select.py:decide", "nodes/select.py:other", "no top-level"),
            ("nodes/select.py:decide", "../other.py:decide", "stay inside"),
            ("max_entries = 3", "max_entries = 0", "max_entries"),
            ("max_entries = 3", "retries = 11", "retries"),
            ("max_entries = 3", "retries = true", "retries"),
            ("max_entries = 3", 'foreach = { over = "before", max = 4 }', "foreach"),
            ("decide.count?", "decide.count", "optional"),
            ("result.choice", "result.note", "required enum or bool"),
            (', finish = "finish"', "", "arms"),
            ('max_entries = 3', 'next = "finish"', "route"),
            ('note = "text?"', 'note = "list[verdict]"', "recursive"),
        ]:
            with self.subTest(new=new), self.assertRaisesRegex(MachineError, error):
                self.machine(LOOP.replace(old, new))
        with self.assertRaisesRegex(MachineError, "exceeds the run budget"):
            self.machine('[run]\nbudget = "1s"\n' + LOOP.replace("max_entries = 3", 'budget = "2s"'))
        self.assertFalse(marker.exists())

    async def test_python_type_error_retries_then_continue_binds_optional_input(self):
        self.machine(LOOP.replace("max_entries = 3", 'retries = 1\nfailure_policy = "continue"')
                     .replace('route = { on = "result.choice", repeat = "decide", finish = "finish" }', 'next = "finish"')
                     .replace('count = "decide.count"', 'count = "decide.count?"'))
        (self.nodes / "select.py").write_text(DECIDE.replace('"choice": choice', '"choice": "invalid"'))
        result = await self.sdk.run(self.root)
        self.assertEqual((result["status"], len(self.host.approvals)), ("failed", 2))
        self.assertIn("outputs.result.choice", result["reason"])
        self.assertEqual(self.host.calls[-1][1]["count"], None)
        self.assertEqual(result["states"]["finish"]["status"], "done")

    async def test_python_emit_contract_rejects_top_level_json_null_and_retries(self):
        (self.nodes / "work.py").write_text('def check(inputs): return {"data": None, "count": False}')
        self.machine('''
[states.check]
entry = true
kind = "python"
run = "nodes/work.py:check"
retries = 1
outputs = { data = "json", count = "int" }
''')
        report = await self.sdk.run(self.root)
        self.assertEqual(report["status"], "failed")
        self.assertEqual(len(self.host.approvals), 2)
        self.assertIn("outputs.data: null is not a value", report["reason"])
        self.assertIn("outputs.count: expected int", report["reason"])

    async def test_python_timeout_never_retries(self):
        self.machine(LOOP.replace("max_entries = 3", 'budget = "1s"\nretries = 2'))
        (self.nodes / "select.py").write_text("def decide(inputs):\n    import time\n    time.sleep(30)")
        run = await asyncio.wait_for(self.sdk.run(self.root), timeout=5)
        self.assertEqual(run["status"], "failed")
        self.assertIn("time limit exceeded", run["reason"])
        self.assertEqual(len(self.host.approvals), 1)

    async def test_checkpoint_mid_foreach_reuses_done_sibling_and_outputs(self):
        machine = self.machine("[run]\nmax_parallel = 2\n" + FAN)
        checkpoints = []

        async def progress(report, checkpoint):
            checkpoints.append(json.loads(json.dumps(checkpoint)))
            items = report["states"]["double"].get("instances", [])
            if sum(i["status"] == "done" for i in items) == 1:
                raise asyncio.CancelledError

        with self.assertRaises(asyncio.CancelledError):
            await self.sdk._run_machine(machine, None, progress=progress)
        self.assertEqual(checkpoints[0]["children"], 0)
        last = checkpoints[-1]
        completed = [x["index"] for x in last["states"]["double"]["instances"] if x["status"] == "done"]
        self.assertEqual(len(completed), 1)
        new = Host()
        run = await FactorySDK(new, new)._run_machine(machine, None, checkpoint=last)
        self.assertEqual(run["status"], "done", run)
        self.assertFalse(any("start" in a["cmd"] for a in new.approvals))
        self.assertNotIn([3, 5, 7][completed[0]], [v.get("value") for _, v in new.calls])
        self.assertEqual(run["states"]["total"]["outputs"]["sum"], 30)
        self.assertEqual(run["transitions"], 4)

    async def test_managed_resume_stops_once_at_transition_limit_and_reports_bad_restore(self):
        self.machine("[run]\nmax_transitions = 1\n" + LOOP)
        request = {"run_id": "run-1", "path": str(self.root)}
        await self.sdk._run_cli(request)
        saved = self.host.snapshots[-1]
        self.assertEqual(saved["report"], self.host.reports[-1])
        self.assertEqual(saved["report"]["status"], "budget_exceeded")
        self.host.restore = {"checkpoint": saved["checkpoint"], "fingerprint": saved["fingerprint"]}
        await self.sdk._run_cli(request)
        self.assertEqual(self.host.reports[-1]["status"], "done")
        self.assertEqual(len(self.host.approvals), 2)
        self.assertEqual(len(self.host.calls), 1)
        self.host.restore["fingerprint"] = "wrong"
        await self.sdk._run_cli(request)
        self.assertIn("changed", self.host.reports[-1]["reason"])
        await self.sdk._run_cli({**request, "path": str(self.root / "missing")})
        self.assertEqual(self.host.reports[-1]["status"], "failed")
        self.assertIn("cannot read machine.toml", self.host.reports[-1]["reason"])

    async def test_managed_invalid_foreach_binding_remains_paused_on_resume(self):
        self.machine(FAN.replace("list[int]", "json"))
        (self.nodes / "work.py").write_text(WORK.replace("[3, 5, 7]", '"not a list"'))
        for _ in range(2):
            await self.sdk._run_cli({"run_id": "run-1", "path": str(self.root)})
            saved = self.host.snapshots[-1]
            self.assertEqual(saved["report"]["status"], "paused", saved)
            self.assertIn("expected a JSON array", saved["report"]["reason"])
            self.host.restore = {"checkpoint": saved["checkpoint"], "fingerprint": saved["fingerprint"]}
        self.assertEqual(len(self.host.approvals), 1)
        self.assertFalse(self.host.calls)

    async def test_managed_detects_changed_python_code_before_another_entry(self):
        self.machine("[run]\nmax_transitions = 1\n" + LOOP)
        request = {"run_id": "run-2", "path": str(self.root)}
        await self.sdk._run_cli(request)
        saved = self.host.snapshots[-1]
        self.host.restore = {"checkpoint": saved["checkpoint"], "fingerprint": saved["fingerprint"]}
        (self.nodes / "select.py").write_text(DECIDE.replace("increment", "another"))
        await self.sdk._run_cli(request)
        report = self.host.reports[-1]
        self.assertEqual(report["name"], "graph")
        self.assertEqual(report["status"], "failed")
        self.assertIn("machine changed", report["reason"])
        self.assertEqual(set(report), {"name", "status", "reason", "states", "transitions", "children"})
        self.assertFalse(self.host.calls)

    async def test_join_uses_each_new_pair_once_across_route_loop(self):
        (self.nodes / "work.py").write_text("""def fork(inputs):
    return {"number": (inputs["prev"] or 0) + 1}
def copy(inputs):
    return inputs
def merge(inputs):
    assert inputs["a"] == inputs["b"]
    return {"again": inputs["a"] < 2}
""")
        self.machine("""
[run]
max_parallel = 1
[states.fork]
entry = true
max_entries = 2
kind = "python"
run = "nodes/work.py:fork"
inputs = { prev = "fork.number?" }
outputs = { number = "int" }
next = ["left", "right"]
[states.left]
max_entries = 2
kind = "python"
run = "nodes/work.py:copy"
inputs = { n = "fork.number" }
outputs = { n = "int" }
next = "merge"
[states.right]
max_entries = 2
kind = "python"
run = "nodes/work.py:copy"
inputs = { n = "fork.number" }
outputs = { n = "int" }
next = "merge"
[states.merge]
max_entries = 2
kind = "python"
run = "nodes/work.py:merge"
join = ["left", "right"]
inputs = { a = "left.n", b = "right.n" }
outputs = { again = "bool" }
route = { on = "again", true = "fork", false = "finish" }
[states.finish]
agent = { prompt = "agent.md" }
""")
        report = await self.sdk.run(self.root)
        self.assertEqual((report["status"], report["transitions"]), ("done", 8), report)
        self.assertEqual(report["states"]["merge"]["entries_used"], 2)
        self.assertEqual(len(self.host.approvals), 8)
        self.assertEqual(len(self.host.calls), 1)

    async def test_agent_budget_preserves_live_handle_and_never_retries(self):
        self.machine("""
[states.wait]
entry = true
budget = "1s"
retries = 2
agent = { prompt = "agent.md" }
""")
        now = [0]
        async def collect(ids, **opts):
            now[0] += 2
            return [{"id": ids[0], "status": "running"}]
        self.host.collect = collect
        with patch("ptc_worker.sdk.factory.monotonic", side_effect=lambda: now[0]):
            result = await self.sdk.run(self.root)
        self.assertEqual(result["status"], "failed")
        self.assertIn("states.wait.budget", result["reason"])
        self.assertEqual(result["children"], 1)
        self.assertTrue(result["states"]["wait"]["may_still_be_running"])
        self.assertEqual(result["states"]["wait"]["id"], "task-0")

    def test_markdown_render_preserves_double_braces_and_substitutes_declared_single_braces(self):
        from ptc_worker.sdk.factory_graph import render
        from ptc_worker.sdk.factory_runtime import runtime_machine

        machine = runtime_machine(
            "brace-test",
            {
                "params": {"item": "demo"},
                "states": [
                    {
                        "id": "step",
                        "entry": True,
                        "subagent": {"prompt": "Use {item}, keep {{title}} and {{item}} intact."},
                    }
                ],
                "transitions": [],
            },
            self.root,
        )
        rendered = render(machine.states["step"], {"item": "demo"}, {})
        self.assertEqual(rendered, "Use demo, keep {{title}} and {{item}} intact.")
