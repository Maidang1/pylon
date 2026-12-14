import { expect, test } from "bun:test"
import { chmodSync, readFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

function childModel(beforeSend?: (task: string) => void) {
  return Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const { input } = await req.json() as { input: { content?: string; output?: string }[] }
      const last = input.at(-1)!
      if (last.content) beforeSend?.(last.content)
      const code = `assert await rlm.inbox() == []
assert (await rlm.inbox.count())["count"] == 0
for msg in ${JSON.stringify(last.content?.split(","))}:
    receipt = await rlm.send("parent", msg)
    assert receipt["delivery"] == "inbox"
print("delivered")`
      const events = [
        last.output !== undefined
          ? { type: "response.output_text.delta", delta: last.output }
          : { type: "response.output_item.done", item: { type: "function_call", id: "fc", call_id: "call",
              name: "python_repl", arguments: JSON.stringify({ code }) } },
        { type: "response.completed", response: { usage: { input_tokens: 1, output_tokens: 2 } } },
      ]
      return new Response(events.map(e => `data: ${JSON.stringify(e)}\n\n`).join(""), {
        headers: { "content-type": "text/event-stream" },
      })
    },
  })
}

test("root inbox retains only unread messages across restarts and keeps the legacy drain shape", async () => {
  const mock = childModel()
  try {
    await withSessionDaemon(async ({ request, snapshot, restart, home }) => {
      const session_id = "inbox-owner"
      const exec = async (code: string) => {
        const end = await request("prompt.submit", { text: "!" + code }, "ptc.exec_end")
        expect(end.payload.error || end.payload.ok).toBe(true)
        return String(end.payload.stdout).trim()
      }
      await request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await snapshot("session.create", { session_id })
      const beta = await exec(`a = await rlm.spawn("one", name="alpha", background=False)
b = await rlm.spawn("two,three", name="beta", background=False)
assert all("delivered" in r["result"] for r in [a, b]), [a, b]
print(b["session_id"])`)
      await restart("SIGKILL")
      await snapshot("session.create", { session_id: "inbox-other" })
      await exec(`assert await rlm.inbox.read() == []
assert await rlm.inbox.count() == {"count": 0, "classes": {}, "oldest_arrived_at_ms": None}`)
      await snapshot("session.attach", { session_id })
      await exec(`counts = await rlm.inbox.count()
assert counts["classes"] == {"agent-message": 3} and counts["count"] == 3, counts
t = counts["oldest_arrived_at_ms"]
assert t > 0 and await rlm.inbox.read(before_ms=t) == []
assert await rlm.inbox.read(sender="alph") == []
assert await rlm.inbox.read(sender="alpha", since_ms=t + 1) == []
assert await rlm.inbox.count() == counts
[row] = await rlm.inbox.read(sender="alpha", since_ms=t, before_ms=t + 1)
assert row["arrived_at_ms"] == t and row["message"] == "one", row
assert row["sender"] == "alpha" and row["inbox_class"] == "agent-message" and row["id"]
assert (await rlm.inbox.count())["count"] == 2`)
      await restart("SIGKILL")
      await snapshot("session.attach", { session_id })
      const dir = join(home, "session-artifacts", session_id)
      const file = join(dir, "inbox.json")
      const unread = readFileSync(file, "utf8")
      if (process.getuid?.() !== 0) {
        chmodSync(dir, 0o555)
        try {
          const failed = await request("prompt.submit", { text: "!await rlm.inbox.read()" }, "ptc.exec_end")
          expect(failed.payload.error).toContain("rlm.inbox.read failed")
          expect(readFileSync(file, "utf8")).toBe(unread)
        } finally {
          chmodSync(dir, 0o755)
        }
        await restart("SIGKILL")
        await snapshot("session.attach", { session_id })
      }
      const legacy = await exec(`import json
print(json.dumps(await rlm.inbox()))
assert await rlm.inbox() == []
assert (await rlm.inbox.count())["count"] == 0`)
      expect(JSON.parse(legacy)).toEqual(["two", "three"].map(message => ({ sender_session_id: beta, message })))
      expect(JSON.parse(readFileSync(file, "utf8"))).toEqual([])
    })
  } finally {
    await mock.stop(true)
  }
}, 25_000)

test("concurrent deliveries preserve all messages and a failed write produces no receipt", async () => {
  await withSessionDaemon(async ({ home, snapshot, request }) => {
    const session_id = "inbox-concurrent"
    const dir = join(home, "session-artifacts", session_id)
    const readOnly = process.getuid?.() !== 0
    const mock = childModel(task => {
      if (task === "denied") chmodSync(dir, 0o555)
    })
    try {
      await request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await snapshot("session.create", { session_id })
      const text = `!workers = await rlm.gather([dict(name=k, task=k + "1," + k + "2") for k in "abc"])
assert all("delivered" in r["result"] for r in workers), workers
assert (await rlm.inbox.count())["count"] == 6
rows = await rlm.inbox.read()
for k in "abc":
    assert [r["message"] for r in rows if r["sender"] == k] == [k + "1", k + "2"], rows
if ${readOnly ? "True" : "False"}:
    failed = await rlm.spawn("denied", background=False)
    assert "rlm.send failed" in failed["result"], failed
    assert (await rlm.inbox.count())["count"] == 0`
      // This cell starts four child kernels and waits for their model and disk round trips.
      const end = await request("prompt.submit", { text }, "ptc.exec_end", 12_000)
      expect(end.payload.error || end.payload.ok).toBe(true)
    } finally {
      if (readOnly) chmodSync(dir, 0o755)
      await mock.stop(true)
    }
  })
}, 15_000)
