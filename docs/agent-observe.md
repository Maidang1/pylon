# Observing and contacting agents

Use the Python kernel to check progress before sending another prompt. Looking at a worker's state or transcript leaves its execution state and unread inbox alone. The `agent-observe` and `agent-message` skill guides show the two workflows.

## Start work and collect results

```python
handles = await rlm.spawn_many([
    dict(name="reader", prompt="Check the parser", thinking="high", owned_paths=[]),
    dict(name="docs", task="Review the examples", owned_paths=[]),
], max_concurrency=2)

rows = await rlm.collect(targets=handles, wait_any=True, timeout_ms=5000)
for row in rows:
    print(row.rlm_child_id, row.session_name, row.status, row.settled)
    if row.settled:
        print(row.answer_text, row.error, row["ok"])
```

`spawn(prompt=..., name=...)` also accepts Pylon's positional task or `task=`. Use only one spelling. A background handle is a dictionary with attribute access. `h.rlm_child_id` equals `h["id"]` and `h.session_dir` is a `Path` while the dictionary stores a string. `background=False`, `wait`, `collect` and `gather` return results using the same convention. The attribute `status` uses `queued`, `running`, `done`, `error` and `cancelled`. The dictionary retains Pylon's `failed` and `killed`. Check `ok` and any verification evidence separately from model completion.

`max_concurrency` limits the number of outstanding spawn requests. The daemon still admits four running workers, serializes overlapping sibling write scopes and lets parents yield their slots during a wait. A timeout returns all selected snapshots. With `wait_any=True`, one settled child suffices. An already settled child also qualifies. Pass pending handles only to wait for the next completion.

Collect by handle, subagent row, task ID, exact session ID or unique child name. Repeated selectors resolve to one row in first-selection order. Explicit selectors can read saved results after restart. Both `collect(targets=None)` and `collect(targets=[])` include all retained direct children. For existing Pylon scripts `collect()` selects resident children and `collect([])` selects none.

The host bounds long answers and supplies a shorter preview. Usage reflects the child's own recorded model requests. `cost_usd` is available only when all requests have recorded prices. `duration_ms` measures the latest assignment and `tool_uses`, `board_posts` and token counts accumulate across resumed turns. `replied_since_task` tracks a successful message to the parent during this assignment.

## Pick a model

```python
matches = await rlm.find_models("review")
if matches:
    worker = await rlm.spawn(
        prompt="Review just the tokenizer", name="tokenizer",
        model=matches[0].selector, thinking="low", subagent_effort="off",
        owned_paths=[],
    )
```

A qualified selector identifies a model on the active provider, for example `responses/review`. Pylon accepts configured model IDs and existing unqualified overrides. Other qualified IDs must appear in the provider's model list. A foreign provider, an unknown qualified model or an unsupported explicit level reported by the catalog fails admission. Offline sessions cannot discover extra models. Choose a level supported by your model. `off` maps to `none`. A child inherits thinking when omitted. Each explicit delegation effort controls that child's descendants and steps down one level per generation. Children keep the parent's workspace and permission boundaries. Pylon does not implement Prime's separate Decision API child or a per-child working directory override.

## Inspect the family

```python
roster = await agent_observe.list_agents()
for agent in roster["agents"]:
    print(agent["relationship"], agent["sessionName"], agent["status"],
          agent["activity"], agent["queuedCount"])

for child in await rlm.list_subagents():
    print(child.session_name, child.progress_note, child.progress_note_at_ms)
    summary = (await agent_observe.get_agent(child))["agent"]
    recent = await agent_observe.recent_messages(child, limit=4, max_chars=400)
    print(summary["messageCount"], recent["messages"])
```

The roster separates `current` from `agents`. Agents consist of the parent, siblings and direct children. Use an exact ID to disambiguate names. Observation also accepts an unambiguous session ID suffix. A root must explicitly request `rlm.agents(include_external=True, include_status=True)` to see independent roots in its workspace. That option grants no access to their transcripts.

A worker can be `running` because a child is working while `isSessionActive` is false. `activity` describes its own model, tool, compaction, other busy work, user attachment or idle state. `inactive` means the child is saved without a live task. `contextTokens` is the latest measured model input when known. A child with a resolved provider and model exposes its configured `contextWindow`. Unknown values remain null. `recent_messages` accepts 1–50 messages and 80–2000 Unicode characters per preview. Top-level `truncated` indicates older messages. The per-message flag indicates shortened text.

```python
n = await rlm.session.count(role="assistant", agent="reader")
rows = await rlm.session.messages(-5, 5, role=("assistant", "tool*"), agent="reader")
for row in rows:
    print(row.index, row.id, row.role, row.timestamp, row.text)
```

Omit `agent` to read your own active branch. Role filtering comes before indexing and slicing. Each row includes the stored Pylon item in `raw`. Tool results use `toolResult` and the filter also accepts `tool`. Compaction summaries appear in order as `compactionSummary`. The existing `rlm.messages(task_id=...)` still returns its original rows for this session or a resident direct child.

## Deliver an update

```python
receipt = await agent_message.send(
    "The parser case is covered. Check escaping next.",
    receiver_role="child", receiver_name="reader",
)
print(receipt.deliveryStatus)
```

Use `receiver_role="parent"` without a name, or address a `sibling` or `child` by name or ID. `await agent_message.send("all", text)` returns a receipt or error for each family member. Messages are limited to 16,384 characters. The sender can burst three deliveries and recovers one per second. A busy child queues up to 20 pending messages for this API. It receives steering between complete model steps, after paired tool outputs. An idle child can resume immediately. Check `queuedAt` or `deliveredAt` to distinguish admission from delivery. Neither implies that a reply was generated.

`await rlm.send(handle, text)` preserves Pylon's FIFO child follow-ups. Its receipt keeps the old dictionary keys `delivery` and `session_id` and exposes the resolved task ID as `.rlm_child_id` for a child target. Parent mail via `rlm.send("parent", text)` remains unread until drained. The separate role-addressed API also wakes a root parent. See [explicit cross-root delivery](agent-messaging.md) for external addresses, wake recovery and the CLI.

A clean empty model response can acknowledge a notification. Human prompts and initial assignments still require an answer or a tool call. A plain model prompt submitted while a model is running receives `turn.accepted` with `delivery="queued"`. Human follow-ups have priority over pending notices in that lane. Direct Python commands and prompts with extra execution options retain their busy errors.

## Resume or retire a child

A board post mentioning `@reader` can wake an eligible saved worker. Duplicate names or IDs in a post wake it at most once. The notice references the committed post. Inspect the post's `mentions` for delivery or failure. The daemon restores the child ID, original scope, verification, model, thinking and delegation settings. Conversation history survives. Local Python variables do not. The depth limit applies when creating a child. Lowering it later still permits an existing eligible child to finish its assignment. An archived tree, changed grant path or provider, missing delegation, failed or interrupted child, or a saved factory worker cannot be resumed through this route.

`await rlm.delete_subagent(child)` retires a direct child, cancels outstanding work in its subtree and removes the branch from subsequent selection. The root records the receipt atomically in `retired-subagents.json`. If that write fails the child remains reachable. Repeating the deletion returns the receipt, including after a restart. Journals remain on disk for accounting.

## Reference behavior

The comparison uses Prime Agent `35ca7fa`. The Python signatures and result attributes come from `prime-agent-runtime/src/rlm/__init__.py` and the two `skills/agent-*/src` packages. The daemon's `rlm_children/host.rs` checks depth at spawn, resolves child options and retires children. `agent_messaging/observe.rs` separates delegated activity from the session's own work. `worker/input.rs` and `agent_engine/turn/model.rs` distinguish queued human input from machine notices. Pylon keeps `rlm.send` as an extension and limits automatic family addressing to this tree.
