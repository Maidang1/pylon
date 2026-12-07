import { expect, test } from "bun:test"
import type { RlmNode } from "../src/client/protocol"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("a crash during a follow-up preserves earlier activity and completed siblings' result previews", async () => {
  await withSessionDaemon(async f => {
    const session_id = "crash-root"
    const longAnswer = "研究結果。".repeat(250) + "END"
    const spawnLeaf = 'await rlm.gather([{"task":"nested report","name":"leaf"}])'
    const followupStarted = Promise.withResolvers<void>()
    const releaseFollowup = Promise.withResolvers<void>()
    const mock = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      async fetch(req) {
        const { input } = await req.json() as { input: { content: string }[] }
        const prompt = input.at(-1)?.content ?? ""
        if (prompt.includes("hold this follow-up")) {
          followupStarted.resolve()
          await releaseFollowup.promise
        }
        const answers: Record<string, string> = { "long report": longAnswer, "nested report": "leaf answer" }
        const output = prompt === "short report" ? {
          type: "response.output_item.done",
          item: { type: "function_call", id: "fc_leaf", call_id: "call_leaf", name: "python_repl", arguments: JSON.stringify({ code: spawnLeaf }) },
        } : { type: "response.output_text.delta", delta: answers[prompt] ?? "first answer" }
        const events = [
          output,
          { type: "response.completed", response: { usage: { input_tokens: 5, output_tokens: 8 } } },
        ]
        return new Response(events.map(ev => `data: ${JSON.stringify(ev)}\n\n`).join(""), {
          headers: { "content-type": "text/event-stream" },
        })
      },
    })
    try {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "test" }, "config.snapshot")
      await f.snapshot("session.create", { session_id })
      const code = `!rows = await rlm.gather([{"task":"long report","name":"report"},{"task":"short report","name":"worker"}])
assert all(row["ok"] for row in rows), rows
await rlm.send(rows[1]["id"], "hold this follow-up")`
      const end = await f.request("prompt.submit", { text: code }, "ptc.exec_end")
      expect(end.payload.ok, String(end.payload.error ?? end.payload.stderr)).toBe(true)
      await followupStarted.promise
      const attach = async () => {
        const tree = await f.request("session.attach", { session_id }, "rlm.tree_update")
        return tree.payload.nodes as RlmNode[]
      }
      const live = await attach()
      const report = live.find(node => node.name === "report")!
      const worker = live.find(node => node.name === "worker")!
      const leaf = live.find(node => node.name === "leaf")!

      await f.restart("SIGKILL")
      const restored = await attach()
      expect(restored).toHaveLength(3)
      expect(report).toMatchObject({ status: "done", result: "研究結果。".repeat(133) + "研", logs: [`[llm.text_done] ${"研究結果。".repeat(16)}…`] })
      expect(worker).toMatchObject({ status: "running", result: "", logs: [
        `[ptc.exec_start] ${spawnLeaf}`, "[ptc.exec_end] ok", "[llm.text_done] first answer",
      ] })
      expect(leaf).toMatchObject({ parent_session_id: worker.session_id, status: "done", result: "leaf answer", logs: ["[llm.text_done] leaf answer"] })
      expect(restored.find(node => node.name === "leaf")).toEqual(leaf)
      expect(restored.find(node => node.name === "report")).toEqual(report)
      expect(restored.find(node => node.name === "worker")).toMatchObject({
        id: worker.id, session_id: worker.session_id, status: "killed",
        result: "Daemon stopped before the task finished.", logs: worker.logs,
      })
      expect(await attach()).toEqual(restored)

      const fresh = await f.request("prompt.submit", { text: `!assert await rlm.collect() == []
await rlm.gather(["new report"])` }, "ptc.exec_end")
      expect(fresh.payload.ok, String(fresh.payload.error ?? fresh.payload.stderr)).toBe(true)
      expect(fresh.payload.spawned_subagents).toBe(1)

      f.replay.length = 0
      await f.request("session.attach", { session_id: report.session_id }, "bg.task_update")
      const answer = f.replay.findLast(event => event.type === "llm.text_done")
      expect(answer?.payload.text).toBe(longAnswer)
      const state = f.replay.findLast(event => event.type === "rlm.task_state")
      expect(state?.payload.result).toBe(longAnswer)
    } finally {
      releaseFollowup.resolve()
      await mock.stop(true)
    }
  })
}, 20_000)
