---
name: agent-observe
description: Check a delegated worker's state, progress and recent conversation without sending a message or waking a saved child.
---

# Inspect a worker

Use this when deciding whether to wait, ask for clarification or collect a result. Start with the family roster in the Python kernel.

```python
roster = await agent_observe.list_agents()
for member in roster["agents"]:
    print(member["relationship"], member["sessionName"], member["status"],
          member.get("activity"), member["queuedCount"])
```

The caller is in `current`. The other rows cover its parent, siblings and direct children. `running` can include delegated work. `isSessionActive` describes the worker's own execution. An `inactive` worker has a saved conversation and no live task.

Use the exact session ID if two names match. Read a small window when the latest progress update is insufficient.

```python
workers = await rlm.list_subagents()
if workers:
    worker = workers[0]
    print(worker.progress_note, worker.progress_note_at_ms)
    row = await agent_observe.get_agent(worker.session_id)
    recent = await agent_observe.recent_messages(worker.session_id, limit=4, max_chars=400)
    for message in recent["messages"]:
        print(message["index"], message["role"], message["text"])
```

Use 1–50 messages and 80–2000 characters per message. The response's `truncated` flag means older rows exist. Each message also reports whether its own text was shortened. Observation never sends another prompt. Keep follow-ups within the authorized task and use `agent_message` for deliberate contact.
