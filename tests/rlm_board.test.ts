import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("board revisions, paging and votes survive restart but stay outside a new root", async () => {
  await withSessionDaemon(async ({ home, ws, request, restart, snapshot, modelInputs }) => {
    const session_id = "board-owner"
    const file = join(home, "session-artifacts", session_id, "swarm-board.json")
    await snapshot("session.create", { session_id })
    const inspect = async () => (await request("rlm.board", {}, "rlm.board_result")).payload
    expect(await inspect()).toMatchObject({ latest_seq: 0, posts: [], claims: [], proposals: [] })
    expect(existsSync(file)).toBe(false)

    const text = `!import json
one = await rlm.board.post("plan", "v1", key="design", metadata={"link": "版本一"})
await rlm.board.post("review", "independent", key="design")
two = await rlm.board.post("plan", "v2", key="design")
assert not one["updated"] and two["updated"]
assert two["post"]["metadata"]["link"] == "版本一"
page = await rlm.board.read(limit=1)
assert page["latest_seq"] == 3 and page["posts"][0]["seq"] == 2, page
second = await rlm.board.read(since_seq=page["posts"][-1]["seq"])
assert [p["message"] for p in second["posts"]] == ["v2"], second
assert not (await rlm.board.read("review", since_seq=2))["posts"]
assert (await rlm.board.claim("tests", note="running"))["acquired"]
await rlm.board.vote("merge", "no")
result = await rlm.board.vote("merge", "yes", rationale="tests passed")
assert result["tally"]["counts"] == {"yes": 1}, result
print(json.dumps(await rlm.board.tally("merge", quorum=2)))`
    const end = await request("prompt.submit", { text }, "ptc.exec_end")
    expect(end.payload.error || end.payload.ok).toBe(true)
    expect(JSON.parse(String(end.payload.stdout))).toMatchObject({
      leader: "yes", total_voters: 1, quorum_met: false, tied: false, votes: [{ voter_session_id: session_id }],
    })
    await restart()
    await snapshot("session.attach", { session_id })
    const state = await inspect()
    expect(state).toMatchObject({
      latest_seq: 3, post_count: 2,
      posts: [{ seq: 2, topic: "review" }, { seq: 3, author: "root", message: "v2", metadata: { link: "版本一" } }],
      claims: [{ owner_session_id: session_id, owner: "root", key: "tests" }],
      proposals: [{ proposal_id: "merge", total_voters: 1, leader: "yes" }],
    })
    const cli = (...args: string[]) => {
      const run = Bun.spawnSync([cliBinary, "session", "board", session_id, ...args], {
        cwd: ws, env: { ...process.env, PYLON_HOME: home, PYLON_SOCK: join(home, "../daemon.sock") },
      })
      expect(run.stderr.toString() || run.exitCode).toBe(0)
      return run.stdout.toString()
    }
    expect(JSON.parse(cli("plan", "--json"))).toMatchObject({ post_count: 1, posts: [{ message: "v2" }] })
    expect(cli()).toContain("Vote · merge")
    const release = await request("prompt.submit", { text: '!assert (await rlm.board.release("tests"))["released"]' }, "ptc.exec_end")
    expect(release.payload.error || release.payload.ok).toBe(true)
    expect((await inspect()).claims).toEqual([])
    await snapshot("session.create", { session_id: "other-root" })
    expect(await inspect()).toMatchObject({ latest_seq: 0, posts: [], claims: [], proposals: [] })
    expect(modelInputs).toHaveLength(0)
  })
}, 20_000)

test("two child kernels share posts, one lease and independent votes with their parent", async () => {
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: { content?: string; output?: string }[] }
      const last = input.at(-1)!
      const code = `choice = ${JSON.stringify(last.content)}
lease = await rlm.board.claim("module")
await rlm.board.post("work", choice, metadata={"won": lease["acquired"]})
await rlm.board.vote("review", choice)
print("checked")`
      const events = [
        last.output !== undefined
          ? { type: "response.output_text.delta", delta: last.output }
          : { type: "response.output_item.done", item: { type: "function_call", id: "fc", call_id: "call",
              name: "python_repl", arguments: JSON.stringify({ code }) } },
        { type: "response.completed", response: { usage: { input_tokens: 4, output_tokens: 2 } } },
      ]
      return new Response(events.map(ev => `data: ${JSON.stringify(ev)}\n\n`).join(""), {
        headers: { "content-type": "text/event-stream" },
      })
    },
  })
  try {
    await withSessionDaemon(async ({ request, snapshot }) => {
      await request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await snapshot("session.create", { session_id: "board-family" })
      const text = `!workers = await rlm.spawn_many([dict(name=k, task=k, owned_paths=[]) for k in ["yes", "no"]])
rows = await rlm.collect(workers, timeout_ms=5000)
assert all(r["ok"] and "checked" in r["result"] for r in rows), rows
posts = (await rlm.board.read("work"))["posts"]
assert {p["author_session_id"] for p in posts} == {r["session_id"] for r in rows}, posts
assert {p["author"] for p in posts} == {"yes", "no"}, posts
[winner] = [p for p in posts if p["metadata"]["won"]]
held = await rlm.board.claim("module")
assert not held["acquired"] and held["claim"]["owner_session_id"] == winner["author_session_id"], held
assert not (await rlm.board.release("module"))["released"]
poll = await rlm.board.tally("review", quorum=2)
assert poll["tied"] and poll["leader"] is None and poll["quorum_met"], poll
poll = (await rlm.board.vote("review", "yes"))["tally"]
assert poll["leader"] == "yes" and poll["counts"] == {"yes": 2, "no": 1}, poll`
      const end = await request("prompt.submit", { text }, "ptc.exec_end")
      expect(end.payload.error || end.payload.ok).toBe(true)
      const view = await request("rlm.board", { topic: "work" }, "rlm.board_result")
      expect(view.payload).toMatchObject({ post_count: 2, claims: [{ key: "module" }], proposals: [{ total_voters: 3 }] })
    })
  } finally {
    await mock.stop(true)
  }
}, 20_000)

test("a board read error is surfaced and cannot overwrite a previous snapshot", async () => {
  await withSessionDaemon(async ({ snapshot, request, home }) => {
    const session_id = "board-failure"
    await snapshot("session.create", { session_id })
    const dir = join(home, "session-artifacts", session_id)
    mkdirSync(dir, { recursive: true })
    const file = join(dir, "swarm-board.json")
    writeFileSync(file, "invalid")
    const failed = await request("prompt.submit", { text: '!await rlm.board.claim("claimed")' }, "ptc.exec_end")
    expect(failed.payload.ok).toBe(false)
    expect(failed.payload.error).toContain("rlm.board.claim failed")
    expect(readFileSync(file, "utf8")).toBe("invalid")
  })
})

test("a committed board mention wakes a completed worker once with a reference to the post", async () => {
  await withSessionDaemon(async ({ request, snapshot, modelInputs }) => {
    await snapshot("session.create", { session_id: "board-mention-root" })
    const text = `!worker = await rlm.spawn("first pass", name="review-1", background=False, owned_paths=[])
plain = await rlm.board.post("@review-1", "user@review-1.example @@review-1", key="k", metadata={"note":"@review-1"})
assert set(plain) == {"post", "updated"}, plain
message = "private board text @review-1 @review-1 @root @missing @" + worker["id"]
receipt = await rlm.board.post("@review-1", message, key="k")
assert receipt["updated"] and receipt["post"]["seq"] == 2, receipt
assert [m["status"] for m in receipt["mentions"]] == ["woken", "self", "not_found", "duplicate"], receipt
assert receipt["mentions"][0]["session_id"] == worker["session_id"]
done = await rlm.wait(worker["id"])
assert done["ok"] and done["owned_paths"] == [] and done["session_id"] == worker["session_id"], done
assert "board @mention from root seq=2" in done["result"] and "since_seq=1" in done["result"], done
assert "private board text" not in done["result"] and "@review-1" not in done["result"]
[post] = (await rlm.board.read(since_seq=1))["posts"]
assert post["message"] == message and "mentions" not in post`
    const end = await request("prompt.submit", { text }, "ptc.exec_end")
    expect(end.payload.error || end.payload.ok).toBe(true)
    expect(end.payload.spawned_subagents).toBe(1)
    expect(modelInputs).toHaveLength(2)

    await snapshot("session.create", { session_id: "board-mention-other" })
    const other = await request("prompt.submit", {
      text: '!result = await rlm.board.post("other", "@review-1")\nassert result["mentions"][0]["status"] == "not_found", result',
    }, "ptc.exec_end")
    expect(other.payload.error || other.payload.ok).toBe(true)
    expect(modelInputs).toHaveLength(2)
  })
}, 15_000)

test("a busy board recipient processes queued notices in order and re-verifies the last turn", async () => {
  await withSessionDaemon(async ({ request, snapshot, modelInputs }) => {
    await snapshot("session.create", { session_id: "board-mention-busy" })
    await request("mode.set", { mode: "full_access" }, "mode.changed")
    const text = `!check = "i=0; while [ ! -e release ] && [ $i -lt 120 ]; do sleep .05; i=$((i+1)); done; test -f release"
worker = await rlm.spawn("start", name="busy", verify=check)
for i in (1, 2):
    receipt = await rlm.board.post("checks", "@busy please review")
    assert receipt["mentions"][0]["status"] == "queued", receipt
fs.write("release", "yes")
done = await rlm.wait(worker["id"])
assert done["verification"]["passed"] and "seq=2" in done["result"], done`
    const end = await request("prompt.submit", { text }, "ptc.exec_end")
    expect(end.payload.error || end.payload.ok).toBe(true)
    expect(modelInputs).toHaveLength(3)
    expect(modelInputs[1]!.at(-1)?.content).toContain("board @mention from root seq=1")
    expect(modelInputs[2]!.at(-1)?.content).toContain("board @mention from root seq=2")
  })
}, 15_000)
