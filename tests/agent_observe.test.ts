import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

async function cell(f: Fixture, code: string) {
  const [, end] = await Promise.all([f.waitForIdle(), f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")])
  expect(end.payload.error || end.payload.ok).toBe(true)
  return String(end.payload.stdout).trim()
}

type Input = { role?: string; content?: string; output?: string }
function stream(answer?: string | { code: string }) {
  const events: unknown[] = []
  if (typeof answer === "string") events.push({ type: "response.output_text.delta", delta: answer })
  else if (answer) events.push({ type: "response.output_item.done", item: {
    type: "function_call", id: "fc", call_id: "call", name: "python_repl", arguments: JSON.stringify(answer),
  } })
  events.push({ type: "response.completed", response: { usage: { input_tokens: 5, output_tokens: 2 } } })
  return new Response(events.map(ev => `data: ${JSON.stringify(ev)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } })
}

test("observe passive children without waking them, then mention once under the original grant and retire", async () => {
  await withSessionDaemon(async f => {
    const session_id = "family-owner"
    await f.snapshot("session.create", { session_id })
    const child = JSON.parse(await cell(f, `import json
handle = await rlm.spawn("界"*300, name="auditor", background=False, owned_paths=["src"])
roster = await agent_observe.list_agents()
assert roster["current"]["isCurrent"] and roster["current"]["activity"] == "tool", roster
[member] = roster["agents"]
assert member["relationship"] == "child" and member["status"] == "idle", member
assert member["parentSessionId"] == "family-owner" and member["rlmChildId"] == handle["id"]
[child] = await rlm.list_subagents()
assert child.active_session_id == child.session_id and child.status == "completed"
print(json.dumps(child))`))
    await f.request("rlm.depth", { depth: 0 }, "rlm.depth_result")
    await f.restart("SIGKILL")
    await f.snapshot("session.create", { session_id: "neighbor" })
    await cell(f, `assert not (await agent_observe.list_agents())["agents"]
for attempt in [agent_observe.get_agent("auditor"), agent_observe.recent_messages("${child.session_id}"), rlm.delete_subagent("${child.id}"), agent_message.send("wrong", receiver_role="child", receiver_name="auditor")]:
    try: await attempt
    except Exception: pass
    else: raise AssertionError("foreign child reachable")
assert (await agent_message.send("all","private"))["receipts"] == []`)
    await f.snapshot("session.attach", { session_id })
    const before = f.modelInputs.length
    await cell(f, `import json
[child] = await rlm.list_subagents()
assert child.active_session_id is None and child.rlm_child_id == "${child.id}"
row = (await agent_observe.get_agent(child.session_name))["agent"]
assert row["status"] == "inactive" and not row["isSessionActive"] and row["activeSessionId"] is None, row
assert len(row["firstMessage"]) == 240
recent = await agent_observe.recent_messages(child.session_id[-8:], limit=1, max_chars=80)
[last] = recent["messages"]
assert recent["truncated"] and last["index"] == row["messageCount"]-1 and last["role"] == "assistant"
assert last["truncated"] and len(last["text"]) == 80, last
assert (await rlm.list_subagents())[0].active_session_id is None
try: await rlm.spawn("blocked", name="new")
except Exception as e: assert "depth" in str(e), e
else: raise AssertionError("spawn bypassed depth")`)
    expect(f.modelInputs).toHaveLength(before)
    await cell(f, `post = await rlm.board.post("work", "@auditor @${child.id} private")
assert [m["status"] for m in post["mentions"]] == ["woken", "duplicate"], post
answer = await rlm.wait(child.rlm_child_id)
assert answer["owned_paths"] == ["src"] and answer["session_id"] == child.session_id, answer
assert "board @mention" in answer["result"] and "private" not in answer["result"], answer
deleted = await rlm.delete_subagent(child)
assert deleted.status == "completed" and await rlm.delete_subagent(child.session_name) == deleted
assert not await rlm.list_subagents() and not await rlm.collect()
assert (await rlm.board.post("work", "@auditor"))["mentions"][0]["status"] == "not_found"`)
    expect(f.modelInputs).toHaveLength(before + 1)
    await f.restart()
    await f.snapshot("session.attach", { session_id })
    await cell(f, `assert not await rlm.list_subagents()
assert (await rlm.delete_subagent("${child.id}")).status == "completed"
assert not (await agent_observe.list_agents())["agents"]
try: await rlm.send("child:auditor", "not allowed")
except Exception: pass
else: raise AssertionError("retired child woke")`)
    expect(f.modelInputs).toHaveLength(before + 1)
  })
}, 40_000)

test("siblings can inspect and steer each other, and broadcast reports a missing saved grant per recipient", async () => {
  const notices: string[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: Input[] }
      const last = input.at(-1)!
      if (last.content === "reader task") return stream("reader ready")
      if (last.content === "ask reader") return stream({ code: `roster = await agent_observe.list_agents()
peer = next(m for m in roster["agents"] if m["relationship"] == "sibling")
assert peer["sessionName"] == "reader" and peer["status"] == "idle", peer
assert (await rlm.session.messages(agent=peer["sessionId"]))[-1].text == "reader ready"
assert (await agent_message.send("verify result", receiver_role="sibling", receiver_name="reader")).receiverRole == "sibling"
ack = await agent_message.send("sent to reader", receiver_role="parent")
assert ack.deliveryStatus == "queued" and ack.receiverRole == "parent", ack
print("acknowledged")` })
      if (last.output) return stream(last.output.includes("acknowledged") ? "routed" : last.output)
      notices.push(last.content ?? "")
      return stream("verified")
    },
  })
  try {
    await withSessionDaemon(async f => {
      const session_id = "siblings"
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await f.snapshot("session.create", { session_id })
      await cell(f, `reader = await rlm.spawn("reader task", name="reader", background=False)`)
      const reporter = await cell(f, `reporter = await rlm.spawn("ask reader", name="reporter", background=False)
assert reporter.answer_text == "routed" and reporter.replied_since_task, reporter
assert (await rlm.wait(reader)).answer_text == "verified"
[mail] = await rlm.inbox()
assert mail["message"] == "sent to reader" and mail["sender_session_id"] == reporter.session_id, mail
print(reporter.session_id)`)
      expect(notices).toHaveLength(1)
      expect(notices[0]).toContain("sibling:reporter")
      await f.restart("SIGKILL")
      unlinkSync(join(f.home, "session-artifacts", reporter, "agent-route.json"))
      await f.snapshot("session.attach", { session_id })
      await cell(f, `result = await agent_message.send("all", "final check")
assert len(result.receipts) == 2, result
[failed] = [r for r in result.receipts if "error" in r]
assert failed.error == "MissingDelegation" and failed.target == "${reporter}", failed
[ok] = [r for r in result.receipts if "deliveryStatus" in r]
assert ok.target["sessionName"] == "reader", ok
[reader] = await rlm.collect("reader", timeout_ms=2500)
assert reader.answer_text == "verified", reader`)
      expect(notices).toHaveLength(2)
      expect(notices[1]).toContain("final check")
    })
  } finally {
    await mock.stop(true)
  }
}, 35_000)

test("role-addressed messages steer a busy child, preserve progress and acknowledge silent notification turns", async () => {
  const inputs: Input[][] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: Input[] }
      inputs.push(input)
      const last = input.at(-1)!
      if (last.content === "initial") return stream({ code: `import asyncio
from pathlib import Path
roster = await agent_observe.list_agents()
assert roster["current"]["relationship"] is None
[parent] = roster["agents"]
assert parent["relationship"] == "parent" and parent["status"] == "running", parent
await rlm.progress_note("checking")
async with asyncio.timeout(15):
    while not Path("release-checker").exists():
        await asyncio.sleep(0.02)
print("work finished")` })
      if (last.content?.includes("steering payload")) return stream("verified")
      if (last.content?.startsWith("[agent-message from")) return stream()
      return stream("unexpected")
    },
  })
  try {
    await withSessionDaemon(async f => {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await f.snapshot("session.create", { session_id: "control" })
      await cell(f, `h = await rlm.spawn("initial", name="checker")`)
      // Let the cold child kernel signal readiness outside any 5s RPC. Hold
      // the tool call until the parent has actually observed the queued steer.
      const ready = () => f.replay.some(e => e.type === "rlm.tree_update" &&
        e.payload.nodes.some((n: { progress_note?: string }) => n.progress_note === "checking"))
      for (let n = 0; n < 500 && !ready(); n++) await Bun.sleep(20)
      expect(ready()).toBe(true)
      await cell(f, `[child] = await rlm.list_subagents()
assert child.progress_note == "checking" and child.progress_note_at_ms > 0, child
receipt = await agent_message.send("steering payload", receiver_role="child", receiver_name="checker")
assert receipt["deliveryStatus"] == "queued" and receipt["queuedAt"], receipt
row = (await agent_observe.get_agent("checker"))["agent"]
assert row["progressNote"] == child.progress_note and row["progressNoteAtMs"] == child.progress_note_at_ms, row
assert row["status"] == "running" and row["queuedCount"] == 1, row`)
      writeFileSync(join(f.ws, "release-checker"), "")
      await cell(f, `assert (await rlm.wait(h["id"]))["result"] == "verified"`)
      await cell(f, `sent = await agent_message.send("all", "FYI")
[ack] = sent["receipts"]
assert ack["deliveryStatus"] == "delivered" and ack["deliveredAt"] and ack["receiverRole"] == "child", ack
assert (await rlm.wait(h["id"]))["status"] == "done"`)
      expect(inputs).toHaveLength(3)
      expect(inputs[1]?.at(-2)?.output).toContain("work finished")
      expect(inputs[1]?.at(-1)?.content).toContain("steering payload")
      await f.restart()
      await f.snapshot("session.attach", { session_id: "control" })
      await cell(f, `[child] = await rlm.list_subagents()
assert child.progress_note == "checking" and child.progress_note_at_ms and not child.active_session_id, child`)
    })
  } finally {
    await mock.stop(true)
  }
}, 35_000)

test("a running child is retired only after durable storage succeeds", async () => {
  const release = Promise.withResolvers<void>()
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch() { await release.promise; return stream("late") },
  })
  try {
    await withSessionDaemon(async f => {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await f.snapshot("session.create", { session_id: "retire" })
      const path = join(f.home, "session-artifacts", "retire", "retired-subagents.json")
      await cell(f, `h = await rlm.spawn("hold", name="busy")`)
      mkdirSync(path)
      await cell(f, `try: await rlm.delete_subagent(h)
except Exception: pass
else: raise AssertionError("write error was hidden")
assert (await rlm.list_subagents())[0].status == "running"`)
      const { rmdirSync } = await import("node:fs")
      rmdirSync(path)
      await cell(f, `d = await rlm.delete_subagent(h)
assert d.status == "cancelled" and not await rlm.list_subagents(), d`)
      expect(existsSync(path)).toBe(true)
      expect(JSON.parse(readFileSync(path, "utf8"))[0].subagent.status).toBe("cancelled")
    })
  } finally {
    release.resolve()
    await mock.stop(true)
  }
}, 30_000)

test("busy plain prompts take priority over queued mail and only human turns retry a clean empty response", async () => {
  const entered = Promise.withResolvers<void>()
  const release = Promise.withResolvers<void>()
  const prompts: string[] = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: Input[] }
      const text = input.at(-1)?.content ?? ""
      prompts.push(text)
      if (text === "busy") {
        entered.resolve()
        await release.promise
        return stream("first answer")
      }
      if (text === "question" && prompts.filter(x => x === text).length > 1) return stream("retry answer")
      return stream()
    },
  })
  try {
    await withSessionDaemon(async f => {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await f.snapshot("session.create", { session_id: "sender" })
      const session_id = "recipient"
      await f.snapshot("session.create", { session_id })
      await f.request("prompt.submit", { text: "busy" }, "turn.accepted")
      await entered.promise
      const receipt = await f.request("rlm.send", { from: "sender", target: session_id, message: "FYI", delivery_mode: "follow_up" }, "rlm.sent")
      expect(receipt.payload.delivery_status).toBe("queued")
      const queued = await f.request("prompt.submit", { text: "question" }, "turn.accepted")
      expect(queued.payload.delivery).toBe("queued")
      expect((await f.request("prompt.submit", { text: "!print(1)" }, "error")).payload.message).toContain("already running")
      const idle = f.waitForIdle()
      release.resolve()
      await idle
      expect(prompts.slice(0, 3)).toEqual(["busy", "question", "question"])
      expect(prompts[3]).toContain("rlm.inbox.read()")
      expect(prompts).toHaveLength(4)
      await f.restart("SIGKILL")
      await f.snapshot("session.attach", { session_id })
      await cell(f, `assert (await rlm.inbox.count())["count"] == 1
[mail] = await rlm.inbox()
assert mail["message"] == "FYI"`)
      expect(prompts).toHaveLength(4)
    })
  } finally {
    release.resolve()
    await mock.stop(true)
  }
}, 30_000)
