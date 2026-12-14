import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ptc_worker.sdk.rlm import RlmSDK
from ptc_worker.sdk.factory_legacy import resolve_subagents
from ptc_worker.sdk.factory_machine import MachineError
from ptc_worker.sdk.continual_harness import HarnessEntry


class ReadOnlyHost:
    def __init__(self):
        self.local = {"login": "登录故障 fixture", "default": "shared fixture", "tests": "shared tests fixture"}
        self.calls = []

    def host_call_sync(self, name, payload):
        self.calls.append((name, payload))
        if name == "rlm.factory.control" and payload == {"action": "spec_list"}:
            return [dict(id="builder", title="Builder", content="report", path="work",
                         arguments={"dag": {}}, metadata={})]
        if name != "harness.snapshot":
            raise AssertionError(f"Unexpected call {name}")
        scope = payload["scope"]
        rows = self.local if scope == "local" else {"login": "user preference"}
        groups = {k: {} for k in ("memory", "prompt", "skill", "subagent", "factory")}
        groups["memory"] = {k: dict(kind="memory", title=k, id=k, scope=scope, content=v) for k, v in rows.items()}
        return dict(file_path=f"/{scope}/harness_state.json", scope=scope, entries=groups,
                    factory_registry=scope == "local", refinements=[])


class HarnessTest(unittest.TestCase):
    def setUp(self):
        self.host = ReadOnlyHost()
        self.rlm = RlmSDK(self.host)
        self.h = self.rlm.harness

    def test_routes_explicit_scope_only_and_refreshes_stale_handles(self):
        self.assertIs(self.rlm.get_harness_state(), self.h)
        g = self.rlm.get_harness_state(global_=True)
        self.assertIs(g, self.rlm.get_harness_state(**{"global": True}))
        self.assertEqual(self.h.get("memory", "global:login"), g.get("memory", "login"))
        self.assertIsNone(g.get("memory", "tests"))
        self.assertEqual(self.h.get("memory", "local:login").scope, "local")
        self.host.local.clear()
        self.assertIsNone(self.h.get("memory", "login"))
        self.assertEqual(g.get("memory", "login").content, "user preference")
        with self.assertRaises(ValueError):
            self.rlm.get_harness_state("/global")
        with self.assertRaises(ValueError):
            g.delete_factory("builder")
        with self.assertRaises(TypeError):
            self.h.get("memory", "x", **{"global": "false"})
        calls_before = len(self.host.calls)
        with self.assertRaises(ValueError):
            g.delete("memory", "local:login")
        with self.assertRaises(ValueError):
            g.get("memory", "local:login")
        with self.assertRaises(ValueError):
            self.h.delete("memory", "local:login", global_=True)
        with self.assertRaises(ValueError):
            self.h.delete("memory", "local:login", **{"global": True})
        self.assertEqual(len(self.host.calls), calls_before)

    def test_search_combines_cjk_bigrams_and_distinct_fields_without_losing_factory_entries(self):
        self.assertEqual(self.h.search("修复登录", kind="memory")[0].id, "login")
        self.assertEqual(self.h.search("fixture tests", limit=1)[0].id, "tests")
        self.assertEqual(self.h.search("report")[0].kind, "factory")
        self.assertEqual(self.h.search("?? a!"), [])
        self.assertEqual(self.h.snapshot()["entries"]["factory"]["builder"]["path"], "work")
        self.assertIn("[local:builder]", self.h.overview())
        with self.assertRaises(TypeError):
            self.h.search("login", limit=True)

    def test_daemon_without_registry_capability_does_not_require_factory_calls(self):
        original = self.host.host_call_sync

        def old_host(name, payload):
            data = original(name, payload)
            if name == "harness.snapshot":
                data.pop("factory_registry")
            return data

        self.host.host_call_sync = old_host
        self.assertEqual(self.rlm.get_harness_state().entries["memory"]["login"].scope, "local")
        self.assertEqual(self.h.snapshot()["entries"]["factory"], {})
        self.assertEqual(len(self.h.list()), 3)
        self.assertEqual(self.h.search("登录")[0].id, "login")
        self.assertTrue(all(name == "harness.snapshot" for name, _ in self.host.calls))
        self.assertEqual(self.h.list("factory")[0].id, "builder")

    def test_malformed_updates_do_not_call_host(self):
        with self.assertRaises(ValueError):
            self.h.create_memory("test", " ")
        with self.assertRaises(TypeError):
            self.h.create_skill("test", "text", reference=["no"])
        with self.assertRaises(ValueError):
            self.h.record_refinement("test", [])
        with self.assertRaises(ValueError):
            self.h.record_refinement("test", "ok", id="")
        with self.assertRaises(TypeError):
            self.h.delete_memory("id", scope="global")
        self.assertEqual(self.host.calls, [])

    def test_role_references_are_resolved_together_without_modifying_stored_dag(self):
        class Roles:
            def get(self, kind, id):
                if id == "check":
                    return HarnessEntry("check", kind, "Review", "Check fixtures",
                                        metadata={"model": "mock", "thinking": "low", "private": 1})

            def list(self, kind, **kwargs):
                return []

        spec = {"nodes": [{"id": "first", "subagent": "check"}]}
        resolved = resolve_subagents(spec, Roles())
        self.assertEqual(resolved["nodes"][0]["subagent"],
                         {"prompt": "Check fixtures", "model": "mock", "thinking": "low"})
        self.assertEqual(spec["nodes"][0]["subagent"], "check")
        spec["nodes"].extend([{"id": "a", "subagent": "no-a"}, {"id": "b", "subagent": "no-b"}])
        with self.assertRaises(MachineError) as exc:
            resolve_subagents(spec, Roles())
        self.assertIn("no-a", str(exc.exception))
        self.assertIn("no-b", str(exc.exception))
