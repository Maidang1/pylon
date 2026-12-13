from __future__ import annotations

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from ptc_worker.sdk.browser import BrowserSDK


class BrowserTests(unittest.TestCase):
    def setUp(self):
        self.browser = BrowserSDK(None)
        self.addCleanup(self.browser.close)

    def test_no_implicit_launch_or_fallback_for_bad_override(self):
        with patch.dict(os.environ, PYLON_BROWSER_PATH="/missing/pylon/chrome"):
            with self.assertRaisesRegex(RuntimeError, "browser.open"):
                self.browser.text()
            with self.assertRaisesRegex(RuntimeError, "PYLON_BROWSER_PATH"):
                self.browser.navigate("about:blank")
            self.browser.close()
            self.browser.cleanup()

    def test_launch_failure_reports_stderr_and_removes_profile(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "bad browser")
            path.write_text('#!/bin/sh\necho "launch denied" >&2\nexit 1\n')
            path.chmod(0o700)
            with patch.dict(os.environ, PYLON_BROWSER_PATH=str(path)), patch("tempfile.tempdir", tmp):
                with self.assertRaisesRegex(RuntimeError, "launch denied"):
                    self.browser.open("about:blank")
                self.assertEqual(list(Path(tmp).iterdir()), [path])

    def test_pipe_session_lifecycle_errors_and_chunked_screenshot(self):
        # Run a CDP peer on the real inherited fds, even on hosts without Chrome.
        with tempfile.TemporaryDirectory() as tmp:
            peer = Path(tmp, "DevTools peer")
            peer.write_text(r'''#!/usr/bin/env python3
import base64, json, os, sys
assert "--remote-debugging-pipe" in sys.argv and "--no-sandbox" not in sys.argv
assert "--user-data-dir=" + os.environ["HOME"] + "/profile" in sys.argv
def send(frame):
    out.write(json.dumps(frame).encode() + b"\0")
    out.flush()
with os.fdopen(3, "rb") as inp, os.fdopen(4, "wb") as out:
    while chunk := inp.read(1):
        raw = bytearray()
        while chunk != b"\0":
            raw += chunk
            chunk = inp.read(1)
        req = json.loads(raw)
        method = req["method"]
        result = {}
        if method == "Target.getTargets":
            result = {"targetInfos": [{"type":"page", "targetId":"tab"}]}
        elif method == "Target.attachToTarget":
            assert req["params"] == {"targetId":"tab", "flatten":True}
            result = {"sessionId":"s1"}
        else:
            assert req["sessionId"] == "s1"
            if method == "Page.navigate":
                if req["params"]["url"] == "file:///missing":
                    result = {"errorText":"net::ERR_FILE_NOT_FOUND"}
                else:
                    send({"method":"Page.lifecycleEvent","params":{"name":"DOMContentLoaded","loaderId":"abc"}})
                    result = {"loaderId":"abc"}
            elif method == "Runtime.evaluate":
                result = {"result":{"value":{"title":"peer","url":"about:blank"}}}
            elif method == "Page.captureScreenshot":
                result = {"data":base64.b64encode(b"x" * 100000).decode()}
        send({"id":req["id"],"result":result})
''')
            peer.chmod(0o700)
            with patch.dict(os.environ, PYLON_BROWSER_PATH=str(peer)), patch("tempfile.tempdir", tmp):
                self.assertEqual(self.browser.open("about:blank")["title"], "peer")
                with self.assertRaisesRegex(RuntimeError, "ERR_FILE_NOT_FOUND"):
                    self.browser.navigate("file:///missing")
                self.assertEqual(self.browser.screenshot(), b"x" * 100000)
                self.browser.close()
                self.assertEqual(list(Path(tmp).iterdir()), [peer])

    @unittest.skipUnless(os.environ.get("PYLON_BROWSER_SMOKE") == "1", "set PYLON_BROWSER_SMOKE=1 for Chrome")
    def test_real_local_chrome(self):
        with tempfile.TemporaryDirectory() as tmp:
            page = Path(tmp, "browser smoke.html")
            page.write_text("""<!doctype html><meta charset="utf-8"><title>Local form</title>
                <input id="name" oninput="document.title = this.value">
                <button onclick="document.querySelector('output').textContent = document.title">Save</button>
                <output></output><textarea readonly></textarea>""")
            browser = self.browser
            self.assertEqual(browser.open(page.as_uri()), {"title": "Local form", "url": page.as_uri()})
            self.assertIn("Save", browser.text())
            value = "O'Connor · 小猫 \"\\"
            browser.fill("#name", value)
            browser.click("button")
            browser.wait_for("output:not(:empty)")
            self.assertEqual(browser.text("output"), value)
            self.assertTrue(browser.screenshot().startswith(b"\x89PNG\r\n\x1a\n"))
            with self.assertRaisesRegex(RuntimeError, "editable"):
                browser.fill("textarea", "bad")
            with self.assertRaisesRegex(RuntimeError, "No element matched"):
                browser.click("#missing")
            with self.assertRaises(TimeoutError):
                browser.wait_for("#missing", timeout=0)
            browser.evaluate("window.name = 'same tab'")
            browser.navigate(page.as_uri() + "#next")
            self.assertEqual(browser.evaluate("window.name"), "same tab")
            browser.close()
            with self.assertRaisesRegex(RuntimeError, "browser.open"):
                browser.screenshot()
            self.assertEqual(browser.open(page.as_uri())["title"], "Local form")
            self.assertEqual(browser.evaluate("window.name"), "")
            browser.close()


if __name__ == "__main__":
    unittest.main()
