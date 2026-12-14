import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ptc_worker.skill_modules import SkillModules


class TestSkillModules(unittest.TestCase):
    def test_personal_package_imports_once_with_relative_imports(self):
        with tempfile.TemporaryDirectory() as tmp:
            init = Path(tmp, "__init__.py")
            init.write_text("from .answer import value")
            Path(tmp, "answer.py").write_text("value = 42")
            packages = [{"name": "pylon-fixture", "path": str(init)}]
            self.addCleanup(sys.modules.pop, "pylon_fixture", None)
            self.addCleanup(sys.modules.pop, "pylon_fixture.answer", None)
            namespace, reserved = {}, set()
            loader = SkillModules()
            first = loader.load(packages, namespace, reserved)
            self.assertEqual(first[0]["error"], "")
            self.assertIn("pylon_fixture", reserved)
            module = namespace["pylon_fixture"]
            self.assertEqual(module.value, 42)
            init.write_text("raise RuntimeError('must not run twice')")
            self.assertEqual(loader.load(packages, namespace, reserved), first)
            self.assertIs(namespace["pylon_fixture"], module)

    def test_failure_reports_actual_error_without_overwriting_a_kernel_name(self):
        with tempfile.TemporaryDirectory() as tmp:
            init = Path(tmp, "__init__.py")
            init.write_text("import missing_pylon_fixture_dependency")
            original = object()
            namespace = {"rlm": original}
            failed, collision = SkillModules().load([
                {"name": "broken-fixture", "path": str(init)},
                {"name": "rlm", "path": str(Path(tmp, "other.py"))},
            ], namespace, set())
            self.assertIn("missing_pylon_fixture_dependency", failed["error"])
            self.assertNotIn("broken_fixture", sys.modules)
            with self.assertRaisesRegex(ImportError, "missing_pylon_fixture_dependency"):
                namespace["broken_fixture"].run()
            self.assertIn("already in use", collision["error"])
            self.assertIs(namespace["rlm"], original)
