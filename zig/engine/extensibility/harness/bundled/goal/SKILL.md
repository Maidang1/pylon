---
name: goal
description: Read an ongoing goal and its token budget, start an explicitly requested goal or report verified completion.
---
Call `await goal.get()` and inspect `goal`, `remaining_tokens` and `completion_budget_report`. An empty goal means the conversation has no persistent objective.

When the user explicitly requests a new ongoing goal, call `await goal.create(objective, token_budget=budget)`. Omit the optional budget to use the local default. Keep existing objectives intact. Identify an observable completion condition and verify it before calling `await goal.complete()`.

If the result has `gate_pending`, the user's quality check still has to run. If the objective is blocked, explain the missing input and follow the host's pause instructions. Reaching a budget limit does not establish completion.
