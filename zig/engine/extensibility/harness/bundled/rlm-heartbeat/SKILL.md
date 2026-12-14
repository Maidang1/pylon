---
name: rlm-heartbeat
description: Set up an agent-owned recurring instruction, pause it or stop it without changing user heartbeats.
---
Use this for a requested recurring check in the current root session. Choose an interval, the condition to inspect and when to stop.

```python
reply = await rlm_heartbeat.create("Check the running tests and report once they finish", interval="5m", label="tests", delivery_mode="follow_up")
job_id = reply["heartbeat"]["id"]
```

The default `steer` mode delivers a notice between model steps. `follow_up` waits for the active turn to end. Read fired instructions with `await rlm.inbox_read(inbox_class="heartbeat")`. This consumes matching instructions.

Inspect `await rlm_heartbeat.list()` before adding another check. Use `await rlm_heartbeat.update(job_id, status="pause")`, `status="resume"` or `await rlm_heartbeat.delete(job_id)`. Stop completed checks. The user's `/heartbeat` jobs have a separate management interface.
