from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import chdir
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

FOREACH = '''
[states.plan]
entry = true
agent = { prompt = "plan.md" }
outputs = { files = "json", branch = "text" }
next = "review"
[states.review]
agent = { prompt = "review.md" }
inputs = { file = "plan.files", branch = "plan.branch" }
foreach = { over = "file", max = 3 }
outputs = { finding = "json", score = "int", note = "text" }
next = "finish"
[states.finish]
agent = { prompt = "finish.md" }
inputs = { findings = "review.finding", scores = "review.score" }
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

    async def collect(self, ids, timeout_ms, *, wait_any):
        assert wait_any
        self.snapshots.append(list(ids))
        self.now += self.advance
        if self.advance:
            return [{**self.handles[i], "status": "running"} for i in ids]
        return [{**self.handles[i], "status": "done", "ok": True, "result": "child answer"} for i in ids]

    async def send(self, task_id, message):
        self.reminders.append((task_id, message))


class TestMachineLibrary(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.enterContext(patch.dict(os.environ, PYLON_MACHINES_DIR=str(root / "empty-bundle")))
        self.workspace = root / "project"
        self.workspace.mkdir()
        self.home = root / "owner's home"
        self.project = self.workspace / ".pylon/machines"
        self.user = self.home / "machines"
        self.runner = Executor()
        self.factory = FactorySDK(self.runner, self.runner, workspace=self.workspace, home=self.home)

    def write(self, root, name, prompt):
        folder = root / name
        folder.mkdir(parents=True)
        (folder / "machine.toml").write_text(f'''format = 1
name = "{name}"
version = 2
description = "Inspect a topic"
author = "Team"
[params]
topic = {{ type = "text" }}
limit = {{ type = "int", default = 1 }}
[states.first]
entry = true
agent = {{ prompt = "prompt.md" }}
''')
        (folder / "prompt.md").write_text(prompt + " {{topic}}")
        return folder

    async def test_list_and_run_share_project_first_resolution(self):
        self.assertEqual(self.factory.list(), {"ok": True, "machines": [], "warnings": []})
        personal = self.write(self.user, "review", "Personal")
        project = self.write(self.project, "review", "Project")
        self.write(self.user, "audit", "Audit")
        self.write(self.project / "nested", "hidden", "Ignored")
        (self.project / "MACHINE.md").write_text("Ignored")
        listing = self.factory.list()
        self.assertEqual([item["name"] for item in listing["machines"]], ["audit", "review"])
        self.assertEqual(listing["machines"][1], {
            "source": "project", "path": str(project), "kind": "directory", "name": "review",
            "version": "2", "author": "Team", "description": "Inspect a topic", "required_params": ["topic"],
        })
        self.assertEqual(listing["warnings"], [])
        self.assertEqual(self.factory.validate("review")["required_params"], ["topic"])
        with self.assertRaisesRegex(MachineError, "params.topic"):
            await self.factory.run("review", params={})
        for target in ("review", personal / "machine.toml", "audit"):
            await self.factory.run(target, params={"topic": "docs"})
        self.assertEqual([call["task"] for call in self.runner.calls], ["Project docs", "Personal docs", "Audit docs"])

    async def test_broken_claim_blocks_user_and_unrelated_machines_still_load(self):
        self.write(self.user, "broken", "Must not run")
        bad = self.write(self.project, "broken", "Broken")
        (bad / "prompt.md").unlink()
        self.write(self.project, "other", "Mismatch").rename(self.project / "wrong")
        self.write(self.user, "healthy", "Healthy")
        listing = self.factory.list()
        self.assertEqual([item["name"] for item in listing["machines"]], ["healthy"])
        self.assertEqual(len(listing["warnings"]), 2)
        self.assertIn(str(bad), listing["warnings"][0])
        self.assertIn("declares the name 'other'", listing["warnings"][1])
        with self.assertRaisesRegex(MachineError, "broken.*cannot read prompt.md"):
            await self.factory.run("broken", params={"topic": "test"})
        with self.assertRaisesRegex(MachineError, "declares the name"):
            self.factory.validate("wrong")
        with self.assertRaisesRegex(MachineError, "no library machine named 'absent'"):
            self.factory.validate("absent")
        self.assertFalse(self.runner.calls)
        (bad / "prompt.md").write_text("Fixed.")
        self.assertEqual(self.factory.validate("broken")["name"], "broken")

    async def test_explicit_paths_bypass_library_and_bare_local_directories_still_work(self):
        self.write(self.workspace, "review", "Local")
        self.write(self.workspace, "old", "Legacy")
        self.write(self.project, "review", "Library")
        for target in ("review", "./review", Path("review"), "review/machine.toml", "old"):
            await self.factory.run(target, params={"topic": "docs"})
        self.assertEqual([call["task"] for call in self.runner.calls],
                         ["Library docs", "Local docs", "Local docs", "Local docs", "Legacy docs"])
        with self.assertRaisesRegex(MachineError, "cannot read machine.toml"):
            self.factory.validate("./missing")

    def test_sdk_uses_current_workspace_and_home_without_a_daemon(self):
        sdk = FactorySDK(None, None)
        self.write(self.project, "project", "Project")
        self.write(self.user, "user", "User")
        self.write(self.home / ".pylon/machines", "default", "Default")
        with chdir(self.workspace), patch.dict(os.environ, HOME=str(self.home), PYLON_HOME=str(self.home)):
            self.assertEqual([m["name"] for m in sdk.list()["machines"]], ["project", "user"])
            del os.environ["PYLON_HOME"]
            self.assertEqual([m["name"] for m in sdk.list()["machines"]], ["default", "project"])

    async def test_cli_run_uses_request_roots_or_absolute_picker_path(self):
        folder = self.write(self.user, "review", "User")
        rpc = AsyncMock()
        sdk = FactorySDK(self.runner, rpc)
        await sdk._run_cli({"workspace": str(self.workspace), "home": str(self.home),
                            "path": "review", "params": {"topic": "by name"}})
        await sdk._run_cli({"path": str(folder), "params": {"topic": "by path"}})
        self.assertEqual([call["task"] for call in self.runner.calls], ["User by name", "User by path"])
        self.assertEqual(rpc.host_call_async.await_count, 2)
        for call in rpc.host_call_async.await_args_list:
            self.assertEqual(call.args[0], "rlm.factory.report")
            self.assertEqual(call.args[1]["report"]["status"], "done")

    def test_offline_picker_lists_only_valid_data_without_importing_the_project(self):
        folder = self.write(self.user, "review", "User")
        broken = self.write(self.project, "script", "Ignored")
        marker = self.workspace / "executed"
        code = f"open({str(marker)!r}, 'w').close()"
        (self.workspace / "sitecustomize.py").write_text(code)
        (broken / "project.py").write_text(code)
        manifest = broken / "machine.toml"
        manifest.write_text(manifest.read_text().replace('agent = { prompt = "prompt.md" }',
                                                          'kind = "python"\nrun = "project.py:run"'))
        script = Path(__file__).resolve().parents[1] / "ptc_worker/factory_validate.py"

        def request(payload):
            result = subprocess.run([sys.executable, "-I", "-S", str(script)], cwd=self.workspace.parent,
                                    env={**os.environ, "PYTHONPATH": str(self.workspace)},
                                    input=json.dumps(payload), capture_output=True, text=True, check=True)
            return json.loads(result.stdout)

        roots = {"workspace": str(self.workspace), "home": str(self.home)}
        library = request({"command": "list", **roots})
        self.assertEqual(library, self.factory.list())
        self.assertIn("states.first.kind", library["warnings"][0])
        self.assertEqual(library["machines"][0]["path"], str(folder))
        plan = request({"path": str(folder)})
        self.assertEqual(plan["required_params"], ["topic"])
        self.assertEqual(request({"path": "review", **roots}), plan)
        self.assertFalse(marker.exists())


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

    async def test_foreach_caps_and_joins_in_input_order_across_collects(self):
        self.machine('[run]\nmax_parallel = 2\nmax_children = 5\nmax_transitions = 2\n', FOREACH)
        (self.root / "review.md").write_text("Check {{file}} on {{branch}}.")
        files = ["{{topic}}", {"id": 7}, False, "skipped"]
        self.runner.outputs["task-1"] = {"files": files, "branch": "main"}
        for i in range(3):
            self.runner.outputs[f"task-{i+2}"] = {"finding": [i], "score": i, "note": f"n{i}"}
        collect = self.runner.collect

        async def out_of_order(ids, timeout_ms, *, wait_any):
            snapshot = await collect(ids, timeout_ms, wait_any=wait_any)
            for child in snapshot:
                child["result"] = child["id"]
                if child["id"] == "task-2" and "task-3" in ids:
                    child["status"] = "running"
            return snapshot[::-1]

        self.runner.collect = out_of_order
        run = await self.factory.run(self.root)
        self.assertEqual((run["status"], run["children"], run["transitions"]), ("done", 5, 2))
        self.assertEqual(self.runner.snapshots, [["task-1"], ["task-2", "task-3"], ["task-2", "task-4"], ["task-5"]])
        for i, call in enumerate(self.runner.calls[1:4]):
            self.assertEqual(call["factory_context"]["inputs"], {"topic": "api", "file": files[i], "branch": "main"})
        self.assertIn("Check {{topic}} on main.", self.runner.calls[1]["task"])
        self.assertIn('Check {"id": 7} on main.', self.runner.calls[2]["task"])
        review = run["states"]["review"]
        self.assertEqual(review["foreach"], {"over": "file", "max": 3, "total": 4, "truncated": 1})
        self.assertEqual([i["id"] for i in review["instances"]], ["task-2", "task-3", "task-4"])
        self.assertEqual([i["session_id"] for i in review["instances"]], ["review", "review-i1", "review-i2"])
        self.assertEqual(review["result"], "task-2\n\ntask-3\n\ntask-4")
        self.assertEqual(review["outputs"], {"finding": [[0], [1], [2]], "score": [0, 1, 2], "note": "n0\n\nn1\n\nn2"})
        self.assertEqual(self.runner.calls[-1]["factory_context"]["inputs"],
                         {"topic": "api", "findings": [[0], [1], [2]], "scores": [0, 1, 2]})

    async def test_empty_foreach_unlocks_earlier_successor_without_an_empty_collect(self):
        before, finish = FOREACH.split("[states.finish]")
        self.machine("[run]\nmax_children = 2\n", "[states.finish]" + finish + before)
        self.runner.outputs["task-1"] = {"files": [], "branch": "main"}
        run = await self.factory.run(self.path)
        self.assertEqual((run["status"], run["children"], run["transitions"]), ("done", 2, 2))
        self.assertEqual(self.runner.snapshots, [["task-1"], ["task-2"]])
        self.assertEqual(run["states"]["review"]["instances"], [])
        self.assertEqual(run["states"]["review"]["outputs"], {"finding": [], "score": []})
        self.assertEqual(self.runner.calls[-1]["factory_context"]["inputs"]["findings"], [])

    async def test_empty_foreach_at_child_budget_and_missing_required_text(self):
        self.runner.outputs["task-1"] = {"files": [], "branch": "main"}
        self.machine("[run]\nmax_children = 1\n", FOREACH.split('next = "finish"')[0])
        self.assertEqual((await self.factory.run(self.root))["status"], "done")
        self.machine(chain=FOREACH.replace("review.finding", "review.note"))
        runner = Executor()
        runner.outputs = self.runner.outputs
        report = await FactorySDK(runner, runner).run(self.root)
        self.assertEqual(report["status"], "failed")
        self.assertIn("review.note has no captured output", report["reason"])
        self.assertEqual(report["children"], 1)

    async def test_single_item_preserves_nested_array_and_nested_json_null(self):
        self.machine(chain=FOREACH.replace('files = "json"', 'files = "list[list[int]]"'))
        self.runner.outputs["task-1"] = {"files": [[2, 3]], "branch": "main"}
        self.runner.outputs["task-2"] = {"finding": {"detail": None}, "score": 0, "note": "one"}
        run = await self.factory.run(self.root)
        self.assertEqual(self.runner.calls[1]["factory_context"]["inputs"]["file"], [2, 3])
        self.assertEqual(run["states"]["review"]["outputs"], {"finding": [{"detail": None}], "score": [0], "note": "one"})

    async def test_foreach_and_static_branch_share_parallel_slots_and_join_once(self):
        chain = FOREACH.replace('next = "review"', 'next = ["review", "audit"]').replace(
            "[states.finish]", '''[states.audit]
agent = { prompt = "plan.md" }
next = "finish"
[states.finish]
join = ["review", "audit"]''')
        self.machine("[run]\nmax_parallel = 2\nmax_transitions = 3\n", chain)
        self.runner.outputs["task-1"] = {"files": [0, 1, 2], "branch": "main"}
        for i in range(2, 5):
            self.runner.outputs[f"task-{i}"] = {"finding": i, "score": i, "note": str(i)}
        run = await self.factory.run(self.root)
        self.assertEqual((run["status"], run["children"], run["transitions"]), ("done", 6, 3))
        self.assertEqual(self.runner.snapshots, [["task-1"], ["task-2", "task-3"], ["task-4", "task-5"], ["task-6"]])
        self.assertEqual(self.runner.calls[-1]["factory_context"]["inputs"]["scores"], [2, 3, 4])

    async def test_foreach_child_failure_keeps_results_without_publishing_partial_outputs(self):
        self.machine("[run]\nmax_parallel = 2\n", FOREACH)
        self.runner.outputs["task-1"] = {"files": [0, 1, 2], "branch": "main"}
        self.runner.outputs["task-2"] = {"finding": "ok", "score": 1, "note": "ok"}
        collect = self.runner.collect

        async def fail_second(ids, timeout_ms, *, wait_any):
            snapshot = await collect(ids, timeout_ms, wait_any=wait_any)
            if "task-3" in ids:
                snapshot[1].update(ok=False, status="failed", result="tool error")
            return snapshot

        self.runner.collect = fail_second
        run = await self.factory.run(self.root)
        self.assertEqual((run["status"], run["children"]), ("failed", 3))
        review = run["states"]["review"]
        first, second, third = review["instances"]
        self.assertEqual(first["outputs"]["finding"], "ok")
        self.assertEqual((second["id"], second["result"]), ("task-3", "tool error"))
        self.assertEqual(third["status"], "pending")
        self.assertNotIn("outputs", review)
        self.assertEqual(run["states"]["finish"]["status"], "pending")

    async def test_foreach_stops_at_child_or_transition_budget(self):
        for field, limit, children in [("max_children", 2, 2), ("max_transitions", 1, 4)]:
            with self.subTest(field=field):
                self.machine(f"[run]\n{field} = {limit}\n", FOREACH)
                runner = Executor()
                runner.outputs["task-1"] = {"files": ["a", "b", "c"], "branch": "main"}
                for i in range(2, 5):
                    runner.outputs[f"task-{i}"] = {"finding": i, "score": i, "note": ""}
                run = await FactorySDK(runner, runner).run(self.root)
                self.assertEqual((run["status"], run["reason"]), ("budget_exceeded", "run." + field))
                self.assertEqual((run["children"], run["transitions"]), (children, 1))
                self.assertEqual(run["states"]["finish"], {"status": "pending"})
                instances = run["states"]["review"]["instances"]
                if field == "max_children":
                    self.assertEqual(instances[0]["id"], "task-2")
                    self.assertEqual([i["status"] for i in instances], ["active", "pending", "pending"])
                else:
                    self.assertEqual(run["states"]["review"]["status"], "done")

    async def test_foreach_repairs_per_child_and_stops_queued_siblings_on_failure(self):
        self.machine("[run]\nmax_parallel = 2\n", FOREACH)
        self.runner.outputs["task-1"] = {"files": [1, 2, 3], "branch": "main"}
        run = await self.factory.run(self.root)
        self.assertEqual([r[0] for r in self.runner.reminders], ["task-2", "task-3"])
        self.assertEqual(run["status"], "failed")
        self.assertIn("review: instance 0: outputs: missing", run["reason"])
        review = run["states"]["review"]
        self.assertEqual(review["status"], "failed")
        self.assertNotIn("outputs", review)
        self.assertEqual([i["status"] for i in review["instances"]], ["failed", "active", "pending"])
        self.assertEqual(run["children"], 3)
        self.assertEqual(run["states"]["finish"]["status"], "pending")

    async def test_foreach_checks_deadline_before_each_spawn(self):
        self.machine('[run]\nbudget = "1s"\n', FOREACH)
        self.runner.outputs["task-1"] = {"files": ["a", "b"], "branch": "main"}
        spawn = self.runner.spawn

        async def slow_spawn(*args, **kwargs):
            handle = await spawn(*args, **kwargs)
            if handle["id"] == "task-2":
                self.runner.now = 2
            return handle

        self.runner.spawn = slow_spawn
        with patch("ptc_worker.sdk.factory.monotonic", side_effect=lambda: self.runner.now):
            report = await self.factory.run(self.root)
        self.assertEqual((report["status"], report["reason"]), ("budget_exceeded", "run.budget"))
        first, second = report["states"]["review"]["instances"]
        self.assertEqual((first["id"], first["status"], second["status"]), ("task-2", "active", "pending"))
        self.assertEqual(report["children"], 2)

    async def test_foreach_labels_stay_unique_within_64_characters(self):
        self.machine(chain=FOREACH.replace('prompt = "finish.md"', 'prompt = "finish.md", name = "review-i1"'))
        with self.assertRaisesRegex(MachineError, "child labels must be unique"):
            self.factory.validate(self.root)
        label = "a" * 64
        chain = FOREACH.split('outputs = { finding')[0].replace('max = 3', 'max = 256')
        self.machine(chain=chain.replace('prompt = "review.md"', f'prompt = "review.md", name = "{label}"'))
        self.runner.outputs["task-1"] = {"files": list(range(256)), "branch": "main"}
        run = await self.factory.run(self.root)
        self.assertEqual((run["status"], run["children"], run["transitions"]), ("done", 257, 1))
        names = [item["session_id"] for item in run["states"]["review"]["instances"]]
        self.assertEqual(len(set(names)), 256)
        self.assertEqual(names[0], label)
        self.assertTrue(names[-1].endswith("-i255"))
        self.assertLessEqual(max(map(len, names)), 64)

    async def test_foreach_validates_manifest_and_runtime_array_shape(self):
        for old, new, field in [
            ('over = "file"', 'over = "topic"', "over"),
            ('over = "file"', 'over = "plan.files"', "over"),
            ('files = "json"', 'files = "text"', "over"),
            (', max = 3', '', "max"),
            ('max = 3', 'max = true', "max"),
            ('max = 3', 'max = 0', "max"),
            ('max = 3', 'max = 257', "max"),
            ('max = 3', 'max = 3, extra = true', "extra"),
        ]:
            with self.subTest(new=new):
                self.machine(chain=FOREACH.replace(old, new))
                with self.assertRaisesRegex(MachineError, f"states.review.foreach.{field}"):
                    await self.factory.run(self.root)
        self.assertFalse(self.runner.calls)
        self.machine(chain=FOREACH.replace('max = 3', 'max = 256'))
        self.assertEqual(self.factory.validate(self.root)["foreach"], {"review": {"over": "file", "max": 256}})
        self.runner.outputs["task-1"] = {"files": "not an array", "branch": "main"}
        report = await self.factory.run(self.root)
        self.assertEqual((report["status"], report["children"]), ("failed", 1))
        self.assertIn("review: foreach.over input 'file': expected a JSON array", report["reason"])
        self.assertEqual(report["states"]["finish"]["status"], "pending")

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
        self.machine(chain=CHAIN.replace("entry = true", "entry = true\nretries = 3"))
        run = await self.factory.run(self.root)
        self.assertEqual(run["status"], "failed")
        self.assertIn("missing finding", run["reason"])
        self.assertIn("missing_output", run["reason"])
        self.assertEqual([r[0] for r in self.runner.reminders], ["task-1"])
        self.assertIn("rlm.factory.emit(finding=...)", self.runner.reminders[0][1])
        self.assertEqual(len(self.runner.calls), 1)
        self.assertEqual(run["states"]["review"]["status"], "pending")

    async def test_repair_targets_only_missing_fields_and_rechecks_the_original_child(self):
        self.machine(chain=CHAIN.replace('finding = "text"', 'finding = "text", meta = "json"'))
        self.runner.outputs["task-1"] = {"finding": "first"}

        async def repair(handle, message):
            self.assertEqual(handle, "task-1")
            self.assertIn("emit(meta=...)", message)
            self.runner.outputs[handle]["meta"] = False

        self.runner.send = repair
        events = []

        async def progress(report, checkpoint):
            events.extend(checkpoint["new_events"])

        run = await self.factory._run_machine(self.factory._library.load(self.root), None, progress=progress)
        self.assertEqual(run["status"], "done")
        self.assertEqual(run["states"]["plan"]["outputs"], {"finding": "first", "meta": False})
        self.assertEqual(self.runner.calls[1]["factory_context"]["inputs"]["item"], "first")
        self.assertEqual([e["kind"] for e in events if e["kind"].startswith("repair")],
                         ["repair_requested", "repaired"])

    async def test_invalid_params_and_machine_fail_before_spawn(self):
        cases = [
            (CHAIN.replace('next = "review"', 'next = "missing"'), "", "unknown target"),
            (CHAIN.replace('next = "review"', 'next = "plan"'), "", "cycles"),
            (CHAIN.replace('item = "plan.finding"', 'item = "finish.finding"'), "", "predecessor"),
            (CHAIN.replace('next = "review"', 'next = ["review", "finish"]'), "", "join"),
            (CHAIN.replace('entry = true', 'resident = true'), "", "states.plan.resident"),
            (CHAIN.replace('finding = "text"', 'finding = "list[file]"'), "", "file ports inside"),
            (CHAIN.replace('prompt = "plan.md"', 'prompt = "plan.md", model = "  "'), "", "agent.model"),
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
        rpc.host_call_async.return_value = {"inputs": {}, "outputs": {"total": "int", "items": "list[int]"}}
        child = FactorySDK(None, rpc)
        with self.assertRaisesRegex(MachineError, "outputs.total: expected int"):
            await child.emit(total=True)
        with self.assertRaisesRegex(MachineError, "undeclared"):
            await child.emit(other=1)
        with self.assertRaisesRegex(MachineError, r"outputs.items\[1\]: expected int"):
            await child.emit(items=[1, False])
        self.assertEqual([call.args[0] for call in rpc.host_call_async.await_args_list],
                         ["rlm.factory.context"] * 3)
