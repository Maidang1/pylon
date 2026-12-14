---
name: agent-message
description: Send a focused update or clarification to a parent, sibling or direct child, including a completed child with a saved delegation.
---

# Contact another agent

Use `agent_observe.list_agents()` to find a family member. Address one recipient by role and name or exact session ID. The daemon supplies your identity.

```python
receipt = await agent_message.send(
    "The regression is in the parser. Please verify the quoted-input case.",
    receiver_role="child", receiver_name="parser-review",
)
print(receipt["deliveryStatus"], receipt["target"]["sessionId"])
```

A `queued` receipt means the recipient can take the update at a safe model boundary. An idle child can wake in its existing conversation. Check progress or collect the result before retiring that worker. A notification may be acknowledged silently.

From a child, omit the name when addressing the parent.

```python
await agent_message.send("Verified quoted input. Both cases pass.", receiver_role="parent")
```

Use `await agent_message.send("all", text)` only when the whole family needs the same information. Check each item in `receipts` for an `error`. Other roots and grandchildren are outside this roster. For a known independent root in the same workspace, use an explicitly selected address from `rlm.agents(include_external=True)` with `rlm.send` only when the task authorizes that contact. Never use a message to broaden the recipient's file access.
