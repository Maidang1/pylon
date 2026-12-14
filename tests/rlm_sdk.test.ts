import { expect, test } from "bun:test"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type RequestBody = { model: string; reasoning?: { effort?: string }; input: { content?: string; output?: string }[] }

async function cell(f: Fixture, code: string) {
  const [, result] = await Promise.all([f.waitForIdle(), f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")])
  expect(result.payload.error || result.payload.ok).toBe(true)
}

test("typed child handles preserve legacy dictionaries, model settings, transcripts and results across daemon restart", async () => {
  const received: RequestBody[] = []
  const both = Promise.withResolvers<void>()
  const longAnswer = "!" + "界".repeat(950)
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      if (req.url.endsWith("/models")) return Response.json({ data: [{ id: "review", reasoning_levels: ["low", "high"] }] })
      const body = await req.json() as RequestBody
      const last = body.input.at(-1)!
      received.push(body)
      if (received.length === 2) both.resolve()
      // Both model calls must be running before either can settle.
      await both.promise
      const events: unknown[] = last.content === "review file"
        ? [{ type: "response.output_item.done", item: {
            type: "function_call", id: "fc", call_id: "call", name: "python_repl",
            arguments: JSON.stringify({ code: 'await rlm.board.post("notes", "checked")\nawait rlm.send("parent", "review done")\nprint("reviewed")' }),
          } }]
        : [{ type: "response.output_text.delta", delta: last.output ? longAnswer : "answer " + last.content }]
      events.push({ type: "response.completed", response: { usage: { input_tokens: 4, output_tokens: 3 } } })
      return new Response(events.map(e => `data: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } })
    },
  })
  try {
    await withSessionDaemon(async f => {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      const session_id = "sdk"
      await f.snapshot("session.create", { session_id: "peer" })
      await f.request("session.rename", { title: "Other root" }, "session.renamed")
      await f.snapshot("session.create", { session_id })
      await cell(f, `import json
from pathlib import Path
[model] = await rlm.find_models("review")
assert model.selector == "responses/review", model
for spec, expected in [
    (dict(model="anthropic/review"), "UnsupportedModelProvider"),
    (dict(model="responses/absent"), "UnknownModel"),
    (dict(model=model.selector, thinking="medium"), "UnsupportedReasoningEffort"),
    (dict(thinking="invalid"), "InvalidReasoningEffort"),
]:
    try: await rlm.spawn(prompt="reject", name="bad", **spec)
    except Exception as e: assert expected in str(e), e
    else: raise AssertionError(spec)
assert not await rlm.list_subagents()
a,b = await rlm.spawn_many([
    dict(prompt="review file", name="reader", model=model.selector, thinking="high", subagent_effort="medium"),
    dict(task="check docs", name="writer", thinking="off"),
], max_concurrency=2)
assert a.name == a["name"] == "reader" and b.session_name == "writer"
assert isinstance(a, dict) and json.loads(json.dumps(a))["id"] == a.rlm_child_id
assert a.session_dir == Path(a["session_dir"]) and a.model == "review"
assert a.subagent_effort == "medium" and b.thinking == "none", (a,b)`)
      await cell(f, `rows = await rlm.list_subagents()
writer = next(c for c in rows if c.session_name == "writer")
x,y = await rlm.collect(targets=[a, writer, "reader"], timeout_ms=3500)
assert x.rlm_child_id == a.id and y.rlm_child_id == b.id and x.settled and y.settled, (x,y)
assert x.status == x["status"] == "done" and x.answer_text == x["result"] == "!"+"界"*950 and x.answer_preview
assert x.duration_ms >= 0 and x.tool_uses == 1 and x.board_posts == 1 and x.cost_usd is None, x
assert x.replied_since_task and not y.replied_since_task
assert (await rlm.inbox())[0]["message"] == "review done"
info = (await agent_observe.get_agent(a))["agent"]
assert info["runtimeKind"] == "subagent" and info["contextTokens"] == 4 and info["contextWindow"] > 4, info
assert (x.input_tokens, x.output_tokens) == (8,6) and y.answer_text == "answer check docs"
assert (await rlm.wait(a)).answer_text == x.answer_text
assert (await rlm.messages(task_id=b, role="user"))[-1]["text"] == "check docs"
assert (await rlm.session.count(role="nonexistent")) == 0`)
      expect(received).toHaveLength(3)
      expect(received.find(r => r.input.at(-1)?.content === "check docs")).toMatchObject({ model: "mock", reasoning: { effort: "none" } })
      expect(received.filter(r => r.model === "review").map(r => r.reasoning?.effort)).toEqual(["high", "high"])
      await f.restart("SIGKILL")
      await f.snapshot("session.attach", { session_id })
      await cell(f, `[reader] = [c for c in await rlm.list_subagents() if c.session_name=="reader"]
assert reader.active_session_id is None and reader.tool_use_count == 1 and reader.replied_since_task
assert len(await rlm.collect(targets=[])) == 2 and await rlm.collect([]) == []
[saved] = await rlm.collect(reader)
assert saved.answer_text == "!"+"界"*950 and saved.tool_uses == saved.board_posts == 1, saved
assert saved.input_tokens == 8 and saved.output_tokens == 6 and saved.ok and saved.replied_since_task, saved
recent = (await agent_observe.recent_messages(reader))["messages"]
assert recent[-3]["toolCalls"] == ["python_repl"] and recent[-2]["role"] == "toolResult", recent
assert await rlm.session.count(role="to*", agent=reader) == 1
assert await rlm.session.count(role=("us*", "assi*"), agent="reader") == 3
[last] = await rlm.session.messages(-1, 1, role=("us*", "assi*"), agent=reader)
assert last.index == 2 and last.role == last.raw["role"] == "assistant" and last.text == saved.answer_text
assert last.timestamp and last.id and not (await agent_observe.get_agent(reader))["agent"]["activeSessionId"]
[external] = [r for r in await rlm.agents(include_external=True, include_status=True) if r.relationship=="external"]
assert external.session_id == "peer" and external.status == "inactive", external
try: await rlm.session.messages(agent=external.session_id)
except Exception: pass
else: raise AssertionError("external transcript leaked")`)
      expect(received).toHaveLength(3)
      await cell(f, `sent = await rlm.send(reader, "follow")
assert sent.rlm_child_id == reader.id and sent.delivery == "queued"
assert sent == {"delivery":"queued","session_id":reader.session_id}
after = await rlm.wait(sent)
assert after.session_id == sent.session_id and "follow" in after.answer_text and after.model == "review"
assert after.thinking == "high" and after.subagent_effort == "medium", after
assert after.tool_uses == after.board_posts == 1 and not after.replied_since_task, after`)
      expect(received).toHaveLength(4)
      expect(received[3]).toMatchObject({ model: "review", reasoning: { effort: "high" } })
      expect(received[3]?.input.some(item => item.content === longAnswer)).toBe(true)
    })
  } finally {
    both.resolve()
    await mock.stop(true)
  }
}, 45_000)
