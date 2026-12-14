import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.host_services import Client, ServiceError, stage
from ptc_worker.sdk.artifact import ArtifactSDK
from ptc_worker.sdk.websearch import WebSearchSDK


class TestServiceSDK(unittest.IsolatedAsyncioTestCase):
    async def test_sdk_only_passes_explicit_arguments_and_never_authorizes_public_uploads(self):
        rpc = AsyncMock()
        artifact = ArtifactSDK(rpc)
        with self.assertRaisesRegex(ValueError, "private"):
            await artifact.publish("report.html", private=False)
        rpc.host_call_async.assert_not_awaited()
        await artifact.publish("report.html", title="Demo")
        rpc.host_call_async.assert_awaited_once_with("artifact.publish", {
            "path": "report.html", "title": "Demo", "slug": None, "namespace": None, "private": True, "update": False,
        })
        await WebSearchSDK(rpc)("a query", timeout=3)
        rpc.host_call_async.assert_awaited_with("websearch", {
            "query": "a query", "timeout": 3, "max_output": 8192, "num_results": None,
        })


class TestHostServices(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.workspace = Path(tmp.name).resolve()
        self.config = dict(workspace=str(self.workspace), max_mb=1, endpoint="http://127.0.0.1:1",
                           namespace="team", credential="fixture-only", timeout=3, provider="serper", num_results=5)
        self.client = Client(self.config)
        self.client.call = Mock()

    def test_staging_excludes_secrets_and_escapes_viewer_content(self):
        folder = self.workspace / "bundle"
        folder.mkdir()
        for name in (".Env", ".env.production", ".secrets.json", "secret.PEM", "private.key", ".git", ".pylon", ".npmrc"):
            (folder / name).write_text("never send")
        (folder / "a <test>.txt").write_text("<script>hi</script>")
        files, title = stage(self.config, {"path": "bundle"})
        self.assertEqual(set(files), {"index.html", "README.md", "a <test>.txt"})
        self.assertIn(b"./a%20%3Ctest%3E.txt", files["index.html"])
        self.assertIn(b"sdk: static", files["README.md"])
        self.assertEqual(title, "bundle")
        files, _ = stage(self.config, {"path": "bundle/a <test>.txt", "title": "<unsafe>"})
        self.assertIn(b"&lt;script&gt;hi", files["index.html"])
        self.assertNotIn(b"<unsafe>", files["index.html"])
        self.assertFalse((folder / "index.html").exists())

    def test_unsafe_paths_and_oversize_files_stop_before_any_http_request(self):
        (self.workspace / ".env").write_text("ignored")
        (self.workspace / "link.txt").symlink_to(self.workspace / ".env")
        (self.workspace / "big.txt").write_bytes(b"x" * (1024 * 1024 + 1))
        for path in (".", ".env", "../outside", "link.txt", "big.txt", "missing.txt"):
            with self.subTest(path=path), self.assertRaises(ServiceError):
                self.client.publish({"path": path})
        for repo in ("../outside", "team/../x", "-org/test", "name", "/test"):
            with self.assertRaises(ServiceError):
                self.client.delete({"repo_id": repo})
        self.client.call.assert_not_called()

    def test_refuse_wrong_visibility_and_require_commit_receipt(self):
        (self.workspace / "index.htm").write_text("<h1>test</h1>")
        args = {"path": "index.htm", "slug": "weekly", "update": True}
        info = dict(id="team/weekly", sdk="static", private=False, sha="previous", siblings=[])
        self.client.call.return_value = info
        with self.assertRaisesRegex(ServiceError, "verified private"):
            self.client.publish(args)
        self.client.call.assert_called_once_with("GET", "/api/spaces/team/weekly", allow_missing=True)
        self.client.call.side_effect = [dict(info, private=True), {"ok": True}]
        with self.assertRaisesRegex(ServiceError, "Publication unconfirmed"):
            self.client.publish(args)

    def test_search_budget_and_empty_or_malformed_results(self):
        self.client.call.return_value = {"organic": [{"title": "long" * 80}]}
        result = self.client.websearch({"query": "one", "max_output": 90})
        self.assertLessEqual(len(result), 90)
        self.assertIn("truncated", result)
        self.client.call.return_value = {"organic": []}
        self.assertIn("No results", self.client.websearch({"query": "none"}))
        self.client.call.return_value = {}
        with self.assertRaisesRegex(ServiceError, "Missing Serper"):
            self.client.websearch({"query": "bad"})
        for option in ("max_output", "timeout", "num_results"):
            with self.assertRaises(ServiceError):
                self.client.websearch({"query": "bad", option: False})
