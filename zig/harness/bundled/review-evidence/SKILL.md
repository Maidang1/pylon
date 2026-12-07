---
name: review-evidence
description: Review a proposed change and support each reported regression with a reachable caller, concrete input and observable outcome.
---
Identify the requested comparison and read the changed behavior in its caller's context. For a staged review, inspect the index. For a working-tree review, account for staged, unstaged and relevant new files.

Trace each candidate finding from a real entry point to an observable consequence. Use existing focused checks when they can resolve uncertainty. Give the location, triggering condition, expected behavior and actual result. Distinguish what the check demonstrated from what source inspection predicts.

Report findings by impact. If the review finds none, say what was inspected and which checks ran. Apply code changes only when requested.
