from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.factory import FactorySDK
from ptc_worker.sdk.factory_machine import MachineError

HEADER = '''format = 1
name = "review"
version = 1
description = "Review a local change"
[params]
topic = { type = "text", default = "api" }
'''

CHAIN = '''
[states.plan]
entry = true
agent = { prompt = "plan.md" }
outputs = { finding = "text" }
next = "review"
[states.review]
agent = { prompt = "review.md" }
inputs = { item = "plan.finding" }
next = "finish"
[states.finish]
agent = { prompt = "finish.md" }
'''


class Executor:
    """First collect leaves work active so the clock can cross a budget."""
    def __init__(self):
        self.calls = []
        self.handles = {}
        self.outputs = {}
        self.now = 0
        self.advance = 0
        self.reminders = []
        self.snapshots = []

    async def host_call_async(self, tool, args):
        assert tool == "rlm.factory.outputs", tool
        return self.outputs.get(args["id"], {})

    async def spawn(self, task, *, name, _factory_context):
        self.calls.append({"task": task, "factory_context": _factory_context})
        handle = {"id": f"task-{len(self.calls)}", "session_id": name}
        self.handles[handle["id"]] = handle
        return handle

    async def collect(self, ids, timeout_ms):
        self.snapshots.append(list(ids))
        self.now += self.advance
        if self.advance:
            return [{**self.handles[i], "status": "running"} for i in ids]
        return [{**self.handles[i], "status": "done", "ok": True, "result": "child answer"} for i in ids]

    async def send(self, task_id, message):
        self.reminders.append((task_id, message))


class TestLocalFactory(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.path = self.root / "machine.toml"
        (self.root / "prompts").mkdir()
        (self.root / "prompts/_context.md").write_text("Topic {{ topic }}.")
        for name, prompt in [("plan", "Plan."), ("review", "Review it."), ("finish", "Finish.")]:
            (self.root / f"{name}.md").write_text(prompt)
        self.runner = Executor()
        self.factory = FactorySDK(self.runner, self.runner)

    def machine(self, run="", chain=CHAIN):
        self.path.write_text(HEADER + run + chain)

    async def test_dependency_binding_is_single_pass_and_unplaced_inputs_are_appended(self):
        self.machine('[run]\nbudget = "1h30m"\nmax_parallel = 1\n')
        self.runner.outputs["task-1"] = {"finding": "{{topic}}"}
        run = await self.factory.run(self.path, params={"topic": "api2"})
        self.assertEqual(run["status"], "done")
        self.assertEqual((run["children"], run["transitions"]), (3, 2))
        self.assertEqual(self.runner.calls[1]["task"], "Topic api2.\n\nReview it.\n\n## Inputs\n- item: {{topic}}")
        self.assertEqual(self.runner.calls[1]["factory_context"]["inputs"], {"topic": "api2", "item": "{{topic}}"})

    async def test_parallel_admission_limit(self):
        self.machine('[run]\nmax_parallel = 2\n', "".join(
            f'\n[states.s{i}]\nentry = true\nagent = {{ prompt = "plan.md" }}\n' for i in range(3)))
        self.assertEqual((await self.factory.run(self.root))["status"], "done")
        self.assertEqual(self.runner.snapshots, [["task-1", "task-2"], ["task-3"]])

    async def test_admission_budgets_return_partial_state(self):
        for field, count in [("max_children", 1), ("max_transitions", 2)]:
            with self.subTest(field=field):
                runner = Executor()
                runner.outputs["task-1"] = {"finding": "ok"}
                self.machine(f"[run]\n{field} = 1\n")
                report = await FactorySDK(runner, runner).run(self.root)
                self.assertEqual((report["status"], report["reason"]), ("budget_exceeded", "run." + field))
                self.assertEqual(len(runner.calls), count)
                self.assertEqual(report["states"]["finish"]["status"], "pending")

    async def test_time_budget_returns_live_child_id(self):
        self.machine('[run]\nbudget = "1s"\n')
        self.runner.advance = 2
        with patch("ptc_worker.sdk.factory.monotonic", side_effect=lambda: self.runner.now):
            run = await self.factory.run(self.path)
        self.assertEqual(run["reason"], "run.budget")
        self.assertEqual(run["states"]["plan"]["id"], "task-1")
        self.assertEqual(run["states"]["plan"]["status"], "active")
        self.assertEqual(len(self.runner.calls), 1)

    async def test_missing_emit_asks_same_child_once_and_stops_dependents(self):
        self.machine()
        run = await self.factory.run(self.root)
        self.assertEqual(run["status"], "failed")
        self.assertIn("missing finding", run["reason"])
        self.assertEqual([r[0] for r in self.runner.reminders], ["task-1"])
        self.assertEqual(len(self.runner.calls), 1)
        self.assertEqual(run["states"]["review"]["status"], "pending")

    async def test_invalid_params_and_machine_fail_before_spawn(self):
        cases = [
            (CHAIN.replace('next = "review"', 'next = "missing"'), "", "unknown target"),
            (CHAIN.replace('next = "review"', 'next = "plan"'), "", "cycles"),
            (CHAIN.replace('item = "plan.finding"', 'item = "finish.finding"'), "", "predecessor"),
            (CHAIN.replace('next = "review"', 'next = ["review", "finish"]'), "", "join"),
            (CHAIN.replace('entry = true', 'resident = true'), "", "states.plan.resident"),
            (CHAIN.replace('finding = "text"', 'finding = "file"'), "", "unsupported type"),
            (CHAIN.replace('prompt = "plan.md"', 'prompt = "plan.md", model = "other"'), "", "agent.model"),
            (CHAIN, '[run]\nbudget = "30m1h"\n', "run.budget"),
            (CHAIN, '[run]\nmax_parallel = false\n', "run.max_parallel"),
            (CHAIN, '[run]\nmax_children = 0\n', "run.max_children"),
            (CHAIN, '[run]\nmax_transitions = 10001\n', "run.max_transitions"),
            (CHAIN, '[run]\nmax_tokens = 100\n', "run.max_tokens"),
        ]
        for chain, run, reason in cases:
            with self.subTest(reason=reason):
                self.machine(run, chain)
                with self.assertRaisesRegex(MachineError, reason):
                    await self.factory.run(self.root)
        self.machine()
        with self.assertRaisesRegex(MachineError, "params.topic"):
            await self.factory.run(self.root, params={"topic": 42})
        with self.assertRaisesRegex(MachineError, "params.unknown"):
            await self.factory.run(self.root, params={"unknown": "value"})
        self.assertEqual(self.runner.calls, [])

    async def test_invalid_emits_do_not_update_ports(self):
        rpc = AsyncMock()
        rpc.host_call_async.return_value = {"inputs": {}, "outputs": {"total": "int"}}
        child = FactorySDK(None, rpc)
        with self.assertRaisesRegex(MachineError, "outputs.total: expected int"):
            await child.emit(total=True)
        with self.assertRaisesRegex(MachineError, "undeclared"):
            await child.emit(other=1)
        self.assertEqual([call.args[0] for call in rpc.host_call_async.await_args_list],
                         ["rlm.factory.context", "rlm.factory.context"])
