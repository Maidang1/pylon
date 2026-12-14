---
name: compact
description: Check how much of a long conversation the model can see and preserve the details needed to continue.
---
Read `await compact.status()` in the Python REPL. The host reports `tokens`, `context_window`, `percent` and `scheduled`. A missing measurement means there has been no model usage report for the current window yet.

At a natural boundary, request a summary with `await compact.run("Retain the failing test, its input, the two changed files and the next check")`. Specify the real items that matter for the task. If a summary is pending, let the current batch finish. A successful request schedules compaction. Check its outcome before relying on the summary.

Python variables survive compaction. Use `harness.search_history(query)` to recover a detail omitted from the summary.
