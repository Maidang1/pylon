import { expect, test } from "bun:test"
import { readFileSync } from "node:fs"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type Query = { input: Array<{ content?: string, output?: string }>, model: string, reasoning?: { effort?: string } }

function provider(reply: (q: Query, index: number) => string | string[]) {
  const requests: Query[] = []
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      if (req.url.endsWith("/models")) return Response.json({ data: ["x/a1", "a-1-large", "a-1"].map(id => ({ id })) })
      const query = await req.json() as Query
      requests.push(query)
      const output = reply(query, requests.length)
      const events: unknown[] = typeof output === "string"
        ? [{ type: "response.output_text.delta", delta: output }]
        : output.map((code, i) => ({ type: "response.output_item.done", item: {
          type: "function_call", id: "fc" + i, call_id: "call" + i,
          name: "python_repl", arguments: JSON.stringify({ code }),
        } }))
      events.push({ type: "response.completed", response: { usage: { input_tokens: 1, output_tokens: 2 } } })
      return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), {
        headers: { "content-type": "text/event-stream" },
      })
    },
  })
  return {
    requests,
    stop: () => server.stop(true),
    async init(f: Fixture) {
      await f.request("config.set", { base_url: server.url.origin, api_key: "test" }, "config.snapshot")
      await f.snapshot("session.create", { session_id: "controls" })
    },
  }
}

async function exec(f: Fixture, code: string) {
  const [, end] = await Promise.all([f.waitForIdle(), f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")])
  expect(end.payload.error || end.payload.ok).toBe(true)
  return String(end.payload.stdout).trim()
}

test("progress is throttled, reaches the roster without steering, and follows a renamed child across restart", async () => {
  const mock = provider(q => {
    const last = q.input.at(-1)!
    return last.output !== undefined ? last.output : [`assert (await rlm.progress_note("checking branch")).accepted
second = await rlm.progress_note("too fast")
assert not second.accepted and 0 < second.retry_after_ms <= 10000
try:
    await rlm.create_session("forbidden")
except Exception as exc:
    assert "ResidentRootRequired" in str(exc), str(exc)
else:
    assert False
assert await rlm.rename("reader") == "reader"
print("noted")`]
  })
  try {
    await withSessionDaemon(async f => {
      await mock.init(f)
      await exec(f, `a = await rlm.spawn("inspect", name="draft", background=False)
assert "noted" in a["result"] and a["name"] == "reader", a
assert a["progress_note"] == "checking branch" and a["progress_note_at_ms"] > 0
assert (await rlm.agents())[0]["progress_note"] == a["progress_note"]
assert (await rlm.inbox_count())["count"] == 0 and await rlm.inbox_read() == []
assert await rlm.rename("assessor", session_id=a) == "assessor"
assert await rlm.rename("owner") == "owner"
try:
    await rlm.rename("invalid", session_id="assessor")
except Exception:
    pass
else:
    assert False`)
      expect(mock.requests).toHaveLength(2)
      await f.restart("SIGKILL")
      const tree = await f.request("session.attach", { session_id: "controls" }, "rlm.tree_update")
      expect(tree.payload.nodes).toMatchObject([{ name: "assessor", progress_note: "checking branch", status: "done" }])
    })
  } finally { mock.stop() }
}, 30_000)

test("model search ranks selectors and create_session sends literal text to an independent root", async () => {
  const mock = provider(() => "separate answer")
  try {
    await withSessionDaemon(async f => {
      await mock.init(f)
      const [id, path] = (await exec(f, `models = await rlm.find_models("A.1", limit=2)
assert [m.id for m in models] == ["a-1", "a-1-large"], models
s = await rlm.create_session("!print('literal')", name="detached", model=models[0].selector, thinking="low")
assert s.model == "a-1" and s.active_session_id == s.session_id
print(s.session_id)
print(s.session_file)`)).split("\n")
      expect(id).not.toBe("controls")
      for (let n = 0; n < 100 && !readFileSync(path!, "utf8").includes("separate answer"); n++) await Bun.sleep(50)
      expect(readFileSync(path!, "utf8")).toContain("separate answer")
      expect(mock.requests).toHaveLength(1)
      expect(mock.requests[0]!.model).toBe("a-1")
      expect(mock.requests[0]!.reasoning?.effort).toBe("low")
      expect(mock.requests[0]!.input.at(-1)?.content).toBe("!print('literal')")
      await exec(f, `assert await rlm.agents() == []
assert any(peer["session_id"] == "` + id + `" for peer in await rlm.agents(include_external=True))`)
    })
  } finally { mock.stop() }
}, 25_000)

test("SDK goals and heartbeats share the durable scheduler without taking over user jobs", async () => {
  await withSessionDaemon(async f => {
    const session_id = "task-controls"
    await f.snapshot("session.create", { session_id })
    const user = await f.request("schedule.add", { request_id: "user-job", prompt: "personal", every_seconds: 300, delivery_mode: "steer" }, "long_tasks.result")
    const userId = user.payload.state.schedules[0].id
    const id = await exec(f, `assert (await goal.get())["goal"] is None
assert (await goal.create("verify", token_budget=825))["remaining_tokens"] == 825
try:
    await goal.create("second")
except Exception as e:
    assert "GoalAlreadyPending" in str(e), str(e)
else:
    assert False
result = await goal.complete()
assert result["goal"]["status"] == "complete" and result["completion_budget_report"]
assert (await rlm_heartbeat.list())["heartbeats"] == []
assert (await rlm_heartbeat.delete("` + userId + `"))["heartbeat"] is None
h = (await rlm_heartbeat.create("inspect", "every 2m", "ci"))["heartbeat"]
assert h["status"] == "active" and h["schedule"]["every_ms"] == 120000 and h["next_run_at"]
h = (await rlm_heartbeat.update(h["id"], status="pause", delivery_mode="follow_up"))["heartbeat"]
assert h["status"] == "paused" and h["next_run_at"] is None
print(h["id"])`)
    await f.restart("SIGKILL")
    await f.snapshot("session.attach", { session_id })
    await exec(f, `[h] = (await rlm_heartbeat.list())["heartbeats"]
assert h["id"] == "` + id + `" and h["label"] == "ci" and h["delivery_mode"] == "follow_up"
assert (await goal.get())["goal"]["status"] == "complete"
await rlm_heartbeat.update(h["id"], interval="1s", instruction="read tests", status="resume")`)
    for (let n = 0; n < 80 && f.modelInputs.length === 0; n++) await Bun.sleep(50)
    expect(String(f.modelInputs[0]?.at(-1)?.content)).toContain("[inbox heartbeat " + id)
    // Wait for the scheduled answer to commit and the turn to settle before submitting another cell.
    for (let n = 0; n < 160; n++) {
      const committed = f.replay.some(e => e.type === "long_tasks.state" &&
        e.payload.schedules.some((j: { run_count: number }) => j.run_count > 0))
      const busy = (await f.snapshot("session.inspect")).payload.busy
      if (committed && !busy) break
      await Bun.sleep(50)
    }
    await exec(f, `h = (await rlm_heartbeat.delete("` + id + `"))["heartbeat"]
assert h["status"] == "cancelled" and h["run_count"] > 0, h
assert (await rlm_heartbeat.list())["heartbeats"] == []
assert (await rlm_heartbeat.list(include_inactive=True))["heartbeats"][0]["id"] == h["id"]
inbox = await rlm.inbox_read(inbox_class="heartbeat")
assert inbox and inbox[0]["message"] == "read tests", inbox`)
    const state = await f.request("long_tasks.get", {}, "long_tasks.state")
    expect(state.payload.schedules[0]).toMatchObject({ id: userId, status: "scheduled", prompt: "personal" })
  })
}, 30_000)

test("SDK compaction runs after the cell, preserves its paired output, and keeps Python variables", async () => {
  const mock = provider((_q, index) => {
    if (index === 1) return [`saved_marker = 42
state = await compact.status()
assert state["context_window"] > 0 and not state["scheduled"]
assert (await compact.run("keep the parser failure"))["scheduled"]
assert (await compact.status())["scheduled"]
print("paired")`]
    if (index === 2) return "Summary of the parser failure"
    return "continued"
  })
  try {
    await withSessionDaemon(async f => {
      await mock.init(f)
      await Promise.all([f.waitForIdle(), f.request("prompt.submit", { text: "check parser" }, "turn.accepted")])
      expect(mock.requests).toHaveLength(3)
      expect(mock.requests[1]!.input.at(-1)?.content).toContain("keep the parser failure")
      expect(JSON.stringify(mock.requests[2]!.input)).toContain("Summary of the parser failure")
      expect(mock.requests[2]!.input.at(-1)?.output).toContain("paired")
      await exec(f, `assert saved_marker == 42 and not (await compact.status())["scheduled"]`)
    })
  } finally { mock.stop() }
}, 25_000)

test("end_turn finishes a successful cell batch, leaves no orphan output and ignores a failed cell's request", async () => {
  const mock = provider((_q, index) => index === 1
    ? ["await rlm.end_turn()", "print('batch still running')"]
    : index === 2 ? ["await rlm.end_turn()\nraise ValueError('failed cell')"] : "recovered")
  try {
    await withSessionDaemon(async f => {
      await mock.init(f)
      const send = (text: string) => Promise.all([f.waitForIdle(), f.request("prompt.submit", { text }, "turn.accepted")])
      await send("finish")
      expect(mock.requests).toHaveLength(1)
      expect(f.replay.filter(e => e.type === "ptc.exec_end")).toHaveLength(2)
      await send("fail and recover")
      expect(mock.requests).toHaveLength(3)
      expect(mock.requests[1]!.input.flatMap(x => x.output || [])).toHaveLength(2)
      expect(mock.requests[1]!.input.some(x => x.output?.includes("batch still running"))).toBe(true)
      expect(mock.requests[2]!.input.at(-1)?.output).toContain("failed cell")
      expect(f.replay.some(e => e.type === "llm.text_done" && e.payload.text === "recovered")).toBe(true)
    })
  } finally { mock.stop() }
}, 25_000)
