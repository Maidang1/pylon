"""One headless Chrome tab per kernel, controlled over private DevTools pipes."""

from __future__ import annotations

import base64
import json
import os
import select
import shutil
import subprocess
import tempfile
import time
from contextlib import ExitStack
from typing import Any


def _executable() -> str:
    override = os.environ.get("PYLON_BROWSER_PATH")
    candidates = [override] if override else [
        "google-chrome", "google-chrome-stable", "chromium", "chromium-browser",
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
    ]
    for candidate in candidates:
        if path := shutil.which(candidate):
            return path
    reason = f"PYLON_BROWSER_PATH={override!r} is not executable" if override else "Chrome/Chromium not found"
    raise RuntimeError(f"{reason}. Install Chrome or Chromium, or set PYLON_BROWSER_PATH to its executable.")


class _Chrome:
    """Synchronous CDP connection. Only one command is outstanding at a time."""

    def __init__(self) -> None:
        executable = _executable()
        self.session = None
        self.sequence = 0
        self.buffer = bytearray()
        with ExitStack() as stack:
            root = stack.enter_context(tempfile.TemporaryDirectory(prefix="pylon-browser-"))
            log = stack.enter_context(tempfile.TemporaryFile())
            # Chrome expects fd 3/4. Remap in the child without preexec_fn in
            # the multithreaded kernel. No user data is interpolated into sh.
            self.process = subprocess.Popen(
                ["/bin/sh", "-c", 'exec "$@" 3<&0 4>&1 </dev/null >/dev/null', "pylon-browser",
                 executable, "--remote-debugging-pipe", "--headless", f"--user-data-dir={root}/profile",
                 "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
                 "--disable-sync", "--disable-extensions", "--password-store=basic", "--use-mock-keychain",
                 "about:blank"],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
                env={**os.environ, "HOME": root, "XDG_CONFIG_HOME": root, "XDG_CACHE_HOME": root},
            )
            stack.callback(self._stop)
            try:
                targets = self.call("Target.getTargets")["targetInfos"]
                target = next((t["targetId"] for t in targets if t["type"] == "page"), None)
                if not target:
                    target = self.call("Target.createTarget", url="about:blank")["targetId"]
                self.session = self.call("Target.attachToTarget", targetId=target, flatten=True)["sessionId"]
                self.call("Page.enable")
                self.call("Page.setLifecycleEventsEnabled", enabled=True)
            except (RuntimeError, OSError) as exc:
                log.seek(0)
                detail = log.read(1500).decode(errors="replace").strip()
                raise RuntimeError(
                    f"Chrome launch failed: {exc}. Check the executable and kernel sandbox permissions "
                    f"(may require full_access). {detail}"
                ) from exc
            self.resources = stack.pop_all()

    def _stop(self) -> None:
        # Chrome exits on DevTools pipe EOF. Bound the wait for worker shutdown.
        with self.process as process:
            process.stdin.close()
            try:
                process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                process.kill()

    def _read(self, deadline: float, method: str) -> dict:
        while (end := self.buffer.find(b"\0")) < 0:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.process.stdout], [], [], remaining)[0]:
                raise TimeoutError(f"Timed out waiting for Chrome {method}")
            data = os.read(self.process.stdout.fileno(), 65536)
            if not data:
                raise RuntimeError("Chrome closed its DevTools pipe")
            self.buffer.extend(data)
        message = json.loads(self.buffer[:end])
        del self.buffer[:end + 1]
        return message

    def call(self, method: str, **params: Any) -> dict:
        self.sequence += 1
        request = {"id": self.sequence, "method": method, "params": params}
        if self.session:
            request["sessionId"] = self.session
        self.process.stdin.write(json.dumps(request).encode() + b"\0")
        self.process.stdin.flush()
        deadline = time.monotonic() + 15
        # A fast local page may finish loading before the navigate reply.
        loaded = set()
        result = None
        while True:
            message = self._read(deadline, method)
            if message.get("id") == self.sequence:
                if "error" in message:
                    raise RuntimeError(f"{method}: {message['error']['message']}")
                result = message["result"]
                if method != "Page.navigate" or "loaderId" not in result or result.get("errorText"):
                    return result
            elif message.get("method") == "Page.lifecycleEvent":
                event = message["params"]
                if event["name"] == "DOMContentLoaded":
                    loaded.add(event["loaderId"])
            if result and result["loaderId"] in loaded:
                return result


class BrowserSDK:
    """Lazy, synchronous browser actions using the Python worker's permissions."""

    def __init__(self, rpc: Any) -> None:
        self._chrome: _Chrome | None = None

    def _page(self) -> _Chrome:
        if self._chrome is None:
            raise RuntimeError("No open browser. Call browser.open(url) first.")
        return self._chrome

    def open(self, url: str) -> dict[str, str]:
        """Navigate the current tab, starting Chrome on the first call."""
        if self._chrome is None:
            self._chrome = _Chrome()
        result = self._chrome.call("Page.navigate", url=url)
        if result.get("errorText"):
            raise RuntimeError(f"Navigation failed: {result['errorText']}")
        return self.evaluate("({url: location.href, title: document.title})")

    navigate = open

    def evaluate(self, expression: str) -> Any:
        """Evaluate a page JavaScript expression and return its JSON value."""
        reply = self._page().call("Runtime.evaluate", expression=expression, returnByValue=True, awaitPromise=True)
        if "exceptionDetails" in reply:
            details = reply["exceptionDetails"]
            raise RuntimeError(details.get("exception", {}).get("description", details["text"]))
        return reply["result"].get("value")

    def wait_for(self, selector: str, timeout: float = 5) -> None:
        """Wait up to timeout seconds for a matching DOM node."""
        deadline = time.monotonic() + timeout
        while not self.evaluate(f"!!document.querySelector({json.dumps(selector)})"):
            if time.monotonic() >= deadline:
                raise TimeoutError(f"No element matched {selector!r} within {timeout}s")
            time.sleep(0.05)

    def _element(self, selector: str, script: str) -> Any:
        return self.evaluate(f"""(() => {{
            const selector = {json.dumps(selector)};
            const el = document.querySelector(selector);
            if (!el) throw Error("No element matched " + selector);
            {script}
        }})()""")

    def text(self, selector: str = "body") -> str:
        """Read rendered text from the first matching element."""
        return self._element(selector, "return el.innerText ?? el.textContent;")

    def click(self, selector: str) -> None:
        """Click the center of the first matching element."""
        point = self._element(selector, """
            el.scrollIntoView({block: "center", inline: "center", behavior: "instant"});
            const rect = el.getBoundingClientRect();
            const x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
            if (el.matches(":disabled") || !el.contains(document.elementFromPoint(x, y)))
                throw Error("Element is disabled or obscured: " + selector);
            return {x, y};
        """)
        for event in ("mousePressed", "mouseReleased"):
            self._page().call("Input.dispatchMouseEvent", type=event, button="left", clickCount=1, **point)

    def fill(self, selector: str, value: str) -> None:
        """Replace a form control's value and dispatch input and change events."""
        self._element(selector, """
            if (!(el instanceof HTMLInputElement || el instanceof HTMLTextAreaElement)
                || el.matches(":disabled") || el.readOnly || el.type === "file")
                throw Error("Expected an editable input or textarea: " + selector);
            el.focus();
            const proto = el instanceof HTMLInputElement ? HTMLInputElement : HTMLTextAreaElement;
            Object.getOwnPropertyDescriptor(proto.prototype, "value").set.call(el, %s);
            if (el.value !== %s) throw Error("Value rejected by " + selector);
            el.dispatchEvent(new Event("input", {bubbles: true}));
            el.dispatchEvent(new Event("change", {bubbles: true}));
        """ % (json.dumps(value), json.dumps(value)))

    def screenshot(self) -> bytes:
        """Capture the current viewport as PNG bytes for display.image()."""
        return base64.b64decode(self._page().call("Page.captureScreenshot", format="png")["data"])

    def close(self) -> None:
        """Stop Chrome and remove the temporary profile. Safe to call repeatedly."""
        if self._chrome is not None:
            chrome, self._chrome = self._chrome, None
            chrome.resources.close()

    cleanup = close
