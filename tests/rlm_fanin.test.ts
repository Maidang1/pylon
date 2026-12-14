import { expect, test } from "bun:test"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("wait_any wakes on a later child and snapshots queued siblings without releasing their scopes", async () => {
  await withSessionDaemon(async ({ snapshot, request }) => {
    await snapshot("session.create", { session_id: "fanin" })
    await request("mode.set", { mode: "full_access" }, "mode.changed")
    // Keep both checks open until the parent explicitly releases them.
    const text = `!import asyncio, json
def gate(path):
    return f"i=0; while [ ! -f {path} ] && [ $i -lt 120 ]; do sleep .05; i=$((i+1)); done; test -f {path}"
assert await rlm.collect(timeout_ms=60000, wait_any=True) == []
handles = await rlm.spawn_many([
    dict(name="slow", task="edit", owned_paths=["src"], verify=gate("release")),
    dict(name="queued", prompt="exports", owned_paths=["src/a"]),
    dict(name="fast", prompt="review", owned_paths=[], verify=gate("reviewed") + " && exit 7"),
], max_concurrency=1)
assert await rlm.collect([], timeout_ms=60000, wait_any=True) == []
assert not any(r["settled"] for r in await rlm.collect(handles, wait_any=True))
async def release_review():
    await asyncio.sleep(.05)
    fs.write("reviewed", "yes")
release = asyncio.create_task(release_review())
first = await rlm.collect(handles + [handles[0]["id"]], timeout_ms=60000, wait_any=True)
await release
again = await rlm.collect(handles, timeout_ms=60000, wait_any=True)
assert again[2] == first[2]
partial = await rlm.collect(handles[:2], timeout_ms=30, wait_any=True)
fs.write("release", "yes")
done = await rlm.collect(handles, timeout_ms=3000)
print(json.dumps([first, partial, done]))`
    const end = await request("prompt.submit", { text }, "ptc.exec_end")
    expect(end.payload.error || end.payload.ok).toBe(true)
    expect(end.payload.spawned_subagents).toBe(3)
    const [first, partial, done] = JSON.parse(String(end.payload.stdout))
    expect(first[0]).toMatchObject({ name: "slow", settled: false })
    expect(first[1]).toMatchObject({ name: "queued", status: "queued", settled: false })
    expect(first[2]).toMatchObject({ name: "fast", status: "done", settled: true, ok: false,
      verification: { exit_code: 7 }, input_tokens: 1, output_tokens: 2, tokens: 3 })
    expect(first[2].duration_ms).toBeGreaterThan(0)
    expect(first[2].duration_ms).toBe(first[2].elapsed_ms)
    expect(first[2]).not.toHaveProperty("cost_usd")
    expect(partial.map((r: { settled: boolean }) => r.settled)).toEqual([false, false])
    expect(done[0]).toMatchObject({ ok: true, settled: true })
    expect(done[1]).toMatchObject({ ok: true, settled: true })
    expect(done[2]).toEqual(first[2])
  })
}, 15_000)

test("a rejected admission stops spawn_many and leaves admitted children collectable", async () => {
  await withSessionDaemon(async ({ snapshot, request, modelInputs }) => {
    await snapshot("session.create", { session_id: "fanin-rejected" })
    const text = `!try:
    await rlm.spawn_many([
        dict(name="accepted", task="read"),
        dict(name="rejected", task="write", owned_paths=["../other"]),
        dict(name="late", task="review"),
    ], max_concurrency=1)
except Exception as error:
    assert "InvalidOwnedPath" in str(error), error
else:
    raise AssertionError("expected rejected spawn")
[row] = await rlm.collect(timeout_ms=3000)
assert row["name"] == "accepted" and row["ok"], row`
    const end = await request("prompt.submit", { text }, "ptc.exec_end")
    expect(end.payload.error || end.payload.ok).toBe(true)
    expect(end.payload.spawned_subagents).toBe(1)
    expect(modelInputs).toHaveLength(1)
  })
})

test("four parents can yield their execution slots to children during collect", async () => {
  await withSessionDaemon(async ({ request, snapshot }) => {
    const ready = Promise.withResolvers<void>()
    let parents = 0
    const mock = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      async fetch(req) {
        const { input } = await req.json() as { input: { content?: string; output?: string }[] }
        const last = input.at(-1)
        let event
        if (last?.content === "parent") {
          if (++parents === 4) ready.resolve()
          await ready.promise
          const code = `handles = await rlm.spawn_many([dict(name="leaf", prompt="child")])
[row] = await rlm.collect(handles, timeout_ms=2000, wait_any=True)
print(row["status"])`
          event = { type: "response.output_item.done", item: { type: "function_call", id: "fc", call_id: "call",
            name: "python_repl", arguments: JSON.stringify({ code }) } }
        } else {
          event = { type: "response.output_text.delta", delta: last?.output ?? "leaf answer" }
        }
        const events = [event, { type: "response.completed", response: { usage: { input_tokens: 2, output_tokens: 3 } } }]
        return new Response(events.map(e => `data: ${JSON.stringify(e)}\n\n`).join(""), {
          headers: { "content-type": "text/event-stream" },
        })
      },
    })
    try {
      await request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await snapshot("session.create", { session_id: "fanin-nested" })
      const text = `!rows = await rlm.gather(["parent"] * 4)
assert all(row["ok"] and "done" in row["result"] for row in rows), rows`
      const end = await request("prompt.submit", { text }, "ptc.exec_end")
      expect(end.payload.error || end.payload.ok).toBe(true)
      expect(parents).toBe(4)
    } finally {
      ready.resolve()
      await mock.stop(true)
    }
  })
}, 15_000)
