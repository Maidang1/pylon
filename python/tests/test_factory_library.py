import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.factory import FactorySDK
from ptc_worker.sdk.factory_library import MachineLibrary
from ptc_worker.sdk.factory_machine import MachineError
from ptc_worker.sdk.factory_markdown import parse_machine_md


def document(name="sample", spec=None):
    if spec is None:
        spec = {"nodes": [{"id": "go", "subagent": {"prompt": "Go."}}]}
    return (f"\ufeff---\nname: {name}\ndescription: \"Check: files\"\nauthor: 'O''Neil'\n---\n"
            f"```json\n{{}}\n```\n```machine-spec\n{json.dumps(spec)}\n```\n").replace("\n", "\r\n").encode()


class LibraryTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, PYLON_MACHINES_DIR=""))
        self.ws = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.home = self.ws / "profile"
        self.lib = MachineLibrary(self.ws, self.home)

    def test_byte_exact_roundtrip_and_shadowing(self):
        src = self.ws / "input.md"
        src.write_bytes(document())
        imported = self.lib.import_machine(src)
        self.assertEqual(Path(imported["path"]).read_bytes(), src.read_bytes())
        self.assertEqual(self.lib.load("sample").author, "O'Neil")
        self.assertEqual(self.lib.load("sample").description, "Check: files")
        out = self.ws / "share/file.md"
        self.lib.export_machine("sample", out)
        self.assertEqual(out.read_bytes(), src.read_bytes())
        src.write_bytes(document().replace(b"Go.", b"Changed."))
        for action in (lambda: self.lib.import_machine(src), lambda: self.lib.export_machine("builder", out)):
            with self.assertRaisesRegex(MachineError, "already exists"):
                action()
        self.assertEqual(Path(imported["path"]).read_bytes(), document())
        self.assertEqual(out.read_bytes(), document())
        project = self.ws / ".pylon/machines/sample"
        project.mkdir(parents=True)
        (project / "MACHINE.md").write_bytes(document())
        (project / "machine.toml").write_text("format=1")
        self.assertEqual(len(self.lib.list()["warnings"]), 1)
        with self.assertRaisesRegex(MachineError, "exists but is broken"):
            self.lib.load("sample")
        project.rename(project.parent / "wrong")
        folder = project.parent / "another"
        folder.mkdir()
        (folder / "MACHINE.md").write_bytes(src.read_bytes())
        self.assertEqual(self.lib.load("sample").states["go"].prompt, "Changed.")

    def test_bad_metadata_specs_and_names_never_install(self):
        for data in (document("../bad"), document("UPPER"), document("end-"),
                     document().replace(b"name:", b"extra:"), document().replace(b"author:", b"name:"),
                     document() + b"```machine-spec\n{}\n```", document(spec={}),
                     document(spec={"states": [{"id": "bad", "entry": True}]}),
                     document(spec={"run": {"max_parallel": 65}, "nodes": [{"id": "a", "subagent": "worker"}]}),
                     document(spec={"nodes": [{"id": "a", "subagent": "worker", "depends_on": ["missing"]}]})):
            (self.ws / "broken.md").write_bytes(data)
            with self.subTest(data=data), self.assertRaises(MachineError):
                self.lib.import_machine("broken.md")
        self.assertFalse(self.home.exists())

    def test_nonconvertible_spec_retains_original_and_leaves_no_partial_directory(self):
        for args in ({"subagent": "harness"}, {"python": {"import": "x", "callable": "go"}},
                     {"subagent": {"prompt": "Go."}, "budget_ms": 1001}):
            content = document(spec={"nodes": [{"id": "go", **args}]})
            (self.ws / "source.md").write_bytes(content)
            with self.assertRaises(MachineError):
                self.lib.convert("source.md", "out")
            self.assertFalse((self.ws / "out").exists())
        self.assertEqual(parse_machine_md(content, "test").content, content)

    def test_compiler_checks_bindings_and_converts_routes(self):
        (self.ws / "machine.toml").write_text('''format = 1
name = "sample"
description = "Example"
version = 1
[params]
topic = {type="text"}
limit = {type="int", default=3}
[types.review]
approved = "bool"
note = "text?"
[states.check]
entry = true
agent = {prompt="prompt.md"}
outputs = {verdict="review"}
route = {on="verdict.approved", true="done", false="done"}
[states.done]
agent = {prompt="prompt.md"}
inputs = {item="check.verdict?"}
''')
        (self.ws / "prompt.md").write_text("{{ topic }}")
        spec = self.lib.compile(".", bindings=["topic=one=two"])
        self.assertEqual(spec["params"], {"topic": "one=two", "limit": 3})
        self.assertEqual(spec["states"][0]["emit"]["records"]["review"], [["approved", "bool"], ["note", "text?"]])
        self.assertEqual(spec["transitions"][0]["when"], {"output": "verdict", "path": "approved", "op": "eq", "value": True})
        self.assertTrue(spec["states"][1]["inputs"][0]["optional"])
        for bindings in ([], ["topic"], ["topic=@missing"], ["topic=hi", "limit=true"], ["unknown=1"]):
            with self.assertRaises(MachineError):
                self.lib.compile(".", bindings=bindings)

    async def _exercise(self, machine, replies):
        answers = iter(replies)
        prompts = []

        class Host:
            async def spawn(self, task, **_):
                prompts.append(task)
                return {"id": str(len(prompts)), "session_id": str(len(prompts))}

            async def collect(self, ids, **_):
                return [{"id": task, "result": next(answers), "ok": True, "status": "done"} for task in ids]

        report = await FactorySDK(Host(), None, workspace=self.ws, home=self.home).run(machine)
        self.assertEqual(report["status"], "done")
        return report["states"], prompts

    async def test_pr_manager_follows_guarded_reentry_then_keeps_the_watcher_handle(self):
        await self._assert_review_loop("pr-manager")

    async def _assert_review_loop(self, machine):
        states, prompts = await self._exercise(machine, [
            '{"pr_url":"local"}', 'Verdict: {"verdict":{"approved":false}}',
            '{"fix_report":{"fixed":["one"]}}', '{"verdict":{"approved":true}}', "watching",
        ])
        self.assertEqual(states["reviewing"]["entries_used"], 2)
        self.assertIn('"fixed": ["one"]', prompts[3])
        self.assertEqual(states["monitoring"]["status"], "resident")
        self.assertEqual(states["monitoring"]["id"], "5")

    @unittest.skipUnless(os.getenv("PRIME_AGENT_SOURCE"), "requires the pinned Prime checkout")
    async def test_prime_factory_examples_execute_and_convert_without_losing_guards(self):
        # Use the upstream files directly. Child replies are fixed and no agent
        # actually inspects a repository, contacts GitHub or starts a watcher.
        root = Path(os.environ["PRIME_AGENT_SOURCE"]) / "prime-agent-runtime/src/rlm/machines"
        manager = root / "pr-manager/MACHINE.md"
        await self._assert_review_loop(manager)
        with self.assertRaisesRegex(MachineError, "guarded transition"):
            self.lib.convert(manager, "unrepresentable")
        self.assertFalse((self.ws / "unrepresentable").exists())
        for key, replies, final, expected in [
            ("builder", ['{"outline":["one","two"]}', "first draft", "second draft", "complete"],
             "collect", {"merged": "complete"}),
            ("review-sweep", ['{"files":["a.py","b.py"]}', "first issue", "second issue", '{"issues":["one"]}'],
             "report", {"issues": ["one"]}),
        ]:
            with self.subTest(machine=key):
                source = root / key / "MACHINE.md"
                states, prompts = await self._exercise(source, replies)
                self.assertEqual(len(prompts), 4)
                self.assertLess(prompts[-1].index(replies[1]), prompts[-1].index(replies[2]))
                self.assertEqual(states[final]["outputs"], expected)
                self.lib.convert(source, key)
                compiled = self.lib.compile(self.ws / key)
                self.assertEqual([state["id"] for state in compiled["states"]], list(states))
