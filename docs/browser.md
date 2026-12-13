# Browser automation in Pylon

The Python worker preloads `browser`. Its synchronous methods share a single headless Chrome or Chromium tab across cells in the same running kernel.

## Setup and permissions

Install Google Chrome or Chromium for macOS or Linux. Pylon checks the usual executable names on `PATH` and the standard macOS application paths. To choose a specific binary, set `PYLON_BROWSER_PATH` in the environment that starts the daemon. For example, on macOS you can use

```sh
export PYLON_BROWSER_PATH="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
```

An invalid override raises an error on the first `open`. No Python package, driver download, or running browser is required.

Chrome runs as a child of the Python kernel, with the same OS restrictions. A sandbox can block network access or prevent Chrome from starting even for a local page. If launch fails, check the reported error and the executable path. A trusted task may need a session that the user explicitly starts with `full_access`. That mode removes Pylon's OS sandbox for the entire kernel. The SDK never escalates, disables Chrome's sandbox, or attaches to a personal browser.

## Example

For a local form with a name field, save button and output element, run this in a Python cell.

```python
from pathlib import Path

page = Path("form.html").resolve().as_uri()
print(browser.open(page))
browser.fill("#name", "Ada")
browser.click("button")
browser.wait_for("output:not(:empty)")
print(browser.text("output"))
display.image(browser.screenshot())
```

The next cell can read the same page. Close the browser when finished.

```python
print(browser.evaluate("document.title"))
browser.close()
```

## Methods

| Method | Behavior |
| --- | --- |
| `open(url)`, `navigate(url)` | Open an absolute URL in the same tab. For a new document, wait for DOMContentLoaded. Return a dictionary with `url` and `title`. |
| `text(selector="body")` | Read the first match's `innerText`, falling back to `textContent`. |
| `click(selector)` | Scroll to the element and click its center. A disabled or covered target raises an error. |
| `fill(selector, value)` | Replace the value of an editable input or textarea with a string and dispatch `input` and `change`. File inputs are unsupported. |
| `wait_for(selector, timeout=5)` | Wait for a matching node in the DOM. Timeout is in seconds. |
| `evaluate(expression)` | Run JavaScript in the page, await a returned promise, and return a JSON-compatible value. |
| `screenshot()` | Return PNG bytes of the viewport. Pass them to `display.image` in the same cell to attach an image. |
| `close()` | Stop Chrome and delete its temporary profile. Repeated calls are safe. |

Selectors use CSS and target the first match in the main document. For asynchronous updates after a click, wait for a selector specific to the expected result. A missing element raises an error on immediate actions.

The first navigation starts Chrome with a fresh temporary profile and private DevTools pipes. Cookies and page state last until `close()` or normal worker shutdown. Kernel snapshots do not restore the live tab. Open the page again after a restart.

## Verification

From the repository root, run the focused tests with Python 3.12 and Bun. Set `PYLON_BROWSER_SMOKE=1` to include the real local HTML tests, which require permission to launch Chrome. Without this flag the tests cover the pipe protocol, error handling, cleanup and worker integration without launching Chrome.

```sh
PYLON_BROWSER_SMOKE=1 python3.12 -m unittest discover -s python/tests -p test_browser.py -v
PYLON_BROWSER_SMOKE=1 bun test tests/browser_sdk.test.ts
```
