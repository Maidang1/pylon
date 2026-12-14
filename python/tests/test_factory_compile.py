"""Offline template, compile and v1 conversion tests. No kernel or provider is needed."""

import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.factory import FactorySDK
from ptc_worker.sdk.factory_compile import compile_machine, compile_template
from ptc_worker.sdk.factory_library import MachineLibrary
from ptc_worker.sdk.factory_machine import MachineError, load_machine
from ptc_worker.sdk.factory_runs import template_documents


HEADER = '''format = 1
name = "inspect"
version = 2
description = "Check a change"
'''

REVIEW = '''
[roles.judge]
model = "fixture/reviewer"
thinking = "high"
[params]
task = {type = "text", description = "The proposed change"}
limit = {type = "int", default = 5}
[run]
max_parallel = 8
budget = "1h2s"
[types.verdict]
choice = " enum(yes,no) "
issues = "list[ issue ]"
[types.issue]
line = "int"
note = "text ?"
[types.unused]
other = "bool"
[states.review]
entry = true
agent = {prompt="review.md", role="judge", rubric="quality.toml", name="review"}
outputs = {result="verdict"}
route = {on="result.choice", no="fix", yes="ship"}
max_entries = 1
retries = 0
[states.fix]
agent = {prompt="review.md", role="judge", thinking="low"}
inputs = {item="review.result"}
[states.ship]
kind = "python"
run = "ship.py:run"
'''

RULES = '''[[rule]]
id = "tests.unpinned"
check = " Does the test cover {{ task }}? "
default = "blocker"
[[rule]]
id = "size"
check = "Check {{limit}}."
default = "nit"
'''


class FactoryCompilerTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.ws = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        home = self.ws / "profile"
        self.enterContext(patch.dict(os.environ, {"PYLON_HOME": str(home), "PYLON_MACHINES_DIR": ""}))
        self.root = self.ws / ".pylon/machines/inspect"
        (self.root / "prompts").mkdir(parents=True)
        (self.root / "review.md").write_text("Review this.\n")
        (self.root / "quality.toml").write_text(RULES)
        (self.root / "ship.py").write_text("raise AssertionError('must never import')\ndef run(inputs): pass\n")
        self.lib = MachineLibrary(self.ws, home)
        self.sdk = FactorySDK(None, None, workspace=self.ws, home=home)

    def manifest(self, body):
        (self.root / "machine.toml").write_text(HEADER + body)

    def source(self, spec):
        path = self.ws / "source.md"
        path.write_text("---\nname: source\ndescription: Example\n---\n```machine-spec\n"
                        + json.dumps(spec) + "\n```\n")
        return path

    def test_describe_is_unbound_and_compilation_uses_only_the_checked_snapshot(self):
        self.manifest(REVIEW)
        (self.root / "prompts/_context.md").write_text("Task {{task}}")
        preview = self.sdk.describe("inspect")
        self.assertEqual(preview["params"], [
            {"name": "task", "type": "text", "description": "The proposed change"},
            {"name": "limit", "type": "int", "default": 5},
        ])
        self.assertEqual(preview["state_files"][0]["paths"], ["prompts/_context.md", "review.md", "quality.toml"])
        self.assertEqual([f["path"] for f in preview["files"]],
                         ["prompts/_context.md", "quality.toml", "review.md", "ship.py"])
        self.assertEqual(preview["files"][1]["text"], RULES)
        machine = load_machine(self.root)
        self.assertEqual(template_documents(machine)["state_files"], preview["state_files"])
        bound = self.sdk.compile("inspect", params={"task": "only in params"})
        self.manifest("broken =")
        (self.root / "quality.toml").write_text("bad")
        self.assertEqual(compile_machine(machine, {"task": "only in params"}), bound)
        self.assertEqual(bound.pop("params"), {"task": "only in params", "limit": 5})
        self.assertEqual(preview["spec"], bound)
        self.assertEqual(compile_template(machine), bound)
        self.assertEqual(bound["run"], {"max_parallel": 8, "budget_ms": 3602000})
        review, fix, ship = bound["states"]
        self.assertEqual((review["max_entries"], review["retries"]), (1, 0))
        self.assertNotIn("max_entries", fix)
        self.assertEqual(review["subagent"]["name"], "review")
        self.assertNotIn("name", fix["subagent"])
        self.assertEqual(review["subagent"]["model"], "fixture/reviewer")
        self.assertEqual(review["subagent"]["thinking"], "high")
        self.assertEqual(fix["subagent"]["thinking"], "low")
        prompt = review["subagent"]["prompt"]
        self.assertTrue(prompt.startswith("Task {task}\n\nReview this.\n\n## Rubric"))
        self.assertIn("- `tests.unpinned` (blocker): Does the test cover {task}?\n"
                      "- `size` (nit): Check {limit}.\n\n## Outputs", prompt)
        self.assertIn("`note`: text (optional)", prompt)
        self.assertNotIn("## Rubric", fix["subagent"]["prompt"])
        self.assertIn("## Inputs", fix["subagent"]["prompt"])
        self.assertEqual(review["emit"]["records"], {
            "verdict": [["choice", "enum(yes, no)"], ["issues", "list[issue]"]],
            "issue": [["line", "int"], ["note", "text?"]],
        })
        self.assertEqual(ship["python"], {"import": "ship", "callable": "run", "path": str(self.root)})
        self.assertEqual([e["to"] for e in bound["transitions"]], ["ship", "fix"])

    def test_role_rubric_and_resident_diagnostics(self):
        for old, new, error in (
            ('role="judge"', 'role="missing"', "unknown role"),
            ('role="judge"', 'role="judge", model="x"', "mutually exclusive"),
            ('thinking="low"', 'thinking=" "', "agent.thinking"),
            ('rubric="quality.toml"', 'rubric="../outside"', "inside the machine"),
            ('result="verdict"', 'result="verdict?"', "optional outputs"),
            ("list[ issue ]", "list[issue?]", "list items cannot be optional"),
            ("retries = 0", "resident = true", "review.resident"),
            ('kind = "python"', 'resident = true\nkind = "python"', "ship.resident"),
        ):
            self.manifest(REVIEW.replace(old, new, 1))
            with self.subTest(change=new), self.assertRaisesRegex(MachineError, error):
                load_machine(self.root)
        self.manifest(REVIEW)
        for rules, error in (
            ("rule=[]", "at least one"),
            (RULES.replace("blocker", "urgent"), "rule\\[0\\].default"),
            (RULES.replace("size", "tests.unpinned"), "appears twice"),
            (RULES.replace("size", "tests..bad"), "dotted lowercase"),
            (RULES.replace("{{limit}}", "{{unknown}}"), "quality.toml.*unknown placeholder"),
            (RULES.replace("{{limit}}", "{limit}"), "double braces"),
            (RULES + "severity='nit'", "unsupported field"),
        ):
            (self.root / "quality.toml").write_text(rules)
            with self.subTest(error=error), self.assertRaisesRegex(MachineError, error):
                load_machine(self.root)

    def test_file_ports_compile_and_reject_nested_or_python_files(self):
        body = '''
[params]
source = {type="file"}
[types.report]
path = "file?"
[states.go]
entry = true
agent = {prompt="review.md"}
outputs = {result="file"}
'''
        self.manifest(body)
        spec = self.lib.compile("inspect", bindings=["source=123"])
        self.assertEqual(spec["params"], {"source": "123"})
        state = spec["states"][0]
        self.assertEqual(state["outputs"][0]["type"], "json")
        self.assertEqual(state["emit"]["outputs"][0]["type"], "file")
        self.assertIn("a file path", state["subagent"]["prompt"])
        with self.assertRaisesRegex(MachineError, "nonempty file path"):
            self.lib.compile("inspect", bindings=["source= "])
        self.manifest(body.replace('result="file"', 'result="list[report]"'))
        with self.assertRaisesRegex(MachineError, r"result\[\].path"):
            load_machine(self.root)
        self.manifest(body.replace('agent = {prompt="review.md"}', 'kind="python"\nrun="ship.py:run"'))
        with self.assertRaisesRegex(MachineError, "python state cannot return"):
            load_machine(self.root)

    async def test_role_rubric_and_resident_reach_foreground_child_without_collect(self):
        self.manifest('''
[params]
task = {type="text"}
limit = {type="int", default=5}
[roles]
judge = {model="fixture/reviewer", thinking="high"}
[states.watch]
entry = true
resident = true
agent = {prompt="review.md", role="judge", thinking="low", rubric="quality.toml"}
''')
        host = AsyncMock()
        host.spawn.return_value = {"id": "child", "session_id": "sub"}
        host.collect.return_value = [{"id": "child", "ok": True, "status": "done", "result": "Ready"}]
        sdk = FactorySDK(host, None, workspace=self.ws)
        report = await sdk.run(self.root, params={"task": "docs"})
        host.collect.assert_not_called()
        self.assertEqual(report["states"]["watch"]["status"], "resident")
        self.assertEqual(host.spawn.call_args.kwargs["model"], "fixture/reviewer")
        self.assertEqual(host.spawn.call_args.kwargs["thinking"], "low")
        self.assertIn("Does the test cover docs?", host.spawn.call_args.args[0])

    def test_markdown_preview_never_resolves_a_role_or_imports_a_workspace_module(self):
        spec = {"nodes": [{"id": "first", "subagent": "absent-role"},
                          {"id": "second", "python": {"import": "absent", "callable": "work"}}]}
        self.lib.import_machine(self.source(spec))
        preview = self.sdk.describe("source")
        self.assertEqual(preview["spec"], spec)
        self.assertEqual(preview["params"], [])
        self.assertIn("absent-role", preview["files"][0]["text"])
        self.assertIn("absent.work", preview["files"][1]["text"])

    def test_json_braces_and_indentation_survive_conversion_and_compilation(self):
        prompt = '    {"result":{item}} and {{item}}'
        spec = {"nodes": [
            {"id": "a", "subagent": {"prompt": "Go"}, "outputs": [{"name": "data", "type": "json"}]},
            {"id": "b", "subagent": {"prompt": prompt},
             "inputs": [{"name": "item", "type": "json", "from": "a.data"}]},
        ]}
        self.lib.convert(self.source(spec), "out")
        self.assertEqual((self.ws / "out/prompts/b.md").read_text(), '    {"result":{{item}}} and {{item}}\n')
        result = self.lib.compile("./out")
        self.assertTrue(result["states"][1]["subagent"]["prompt"].startswith('    {"result":{item}} and {item}'))

    def test_optional_json_record_field_can_be_omitted_but_not_null(self):
        self.manifest('''
[types.job]
extra = "json?"
[params]
job = {type="job"}
[states.go]
entry = true
agent = {prompt="review.md"}
''')
        self.assertEqual(self.lib.compile("inspect", bindings=["job={}"])["params"], {"job": {}})
        with self.assertRaisesRegex(MachineError, "params.job.extra: null"):
            self.lib.compile("inspect", bindings=['job={"extra":null}'])

    def test_convert_rejects_conflicting_and_malformed_emit_contracts_without_losing_fields(self):
        def state(sid, fields):
            return {"id": sid, "subagent": {"prompt": "Write it."},
                    "outputs": [{"name": "data", "type": "json"}],
                    "emit": {"outputs": [{"name": "data", "type": "report"}],
                             "records": {"report": fields}}}

        first = state("a", [["total", "int"]])
        for fields, diagnostic in (
            ([["total", "bool"]], "conflicting record"),
            ([["total", "int"], ["total", "int"]], "duplicate field"),
            ([["total", "int", "bad"]], "pairs"),
            ([["total", "file"]], "nested file"),
            ([["total", "report?"]], "recursive records"),
        ):
            spec = {"nodes": [first, state("b", fields)]}
            with self.subTest(fields=fields), self.assertRaisesRegex(MachineError, diagnostic):
                self.lib.convert(self.source(spec), "out")
            self.assertFalse((self.ws / "out").exists())

    def test_conversion_reports_all_losses_and_invalid_joins_before_creating_output(self):
        spec = {"params": {"x": 1}, "run": {"budget_ms": 2501}, "nodes": [
            {"id": "a", "subagent": "worker", "budget_ms": 1001},
            {"id": "b", "python": {"import": "script", "callable": "run"}},
            {"id": "c", "subagent": {"prompt": "Go", "reply": {}, "tools": []}},
        ]}
        with self.assertRaises(MachineError) as error:
            self.lib.convert(self.source(spec), "out")
        for part in ("params", "run.budget_ms", "state a.budget_ms", "worker", "script.run", "reply", "tools"):
            self.assertIn(part, str(error.exception))
        self.assertFalse((self.ws / "out").exists())

        states = [{"id": name, "entry": name != "c", "subagent": {"prompt": name}} for name in "abc"]
        join = {"from": ["a", "b"], "to": "c"}
        plain = {"from": "a", "to": "c", "when": None}
        for edges, message in (([join, join], "more than one join"), ([join, plain], "both a join"),
                               ([plain, join], "both a join"), ([{"from": ["a"], "to": "c"}], "at least two")):
            source = self.source({"states": states, "transitions": edges})
            with self.subTest(edges=edges), self.assertRaisesRegex(MachineError, message):
                self.lib.convert(source, "out")
            self.assertFalse((self.ws / "out").exists())
