import { expect, test } from "bun:test"
import type { RlmNode } from "./helpers/protocol"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("subagent details survive reattach and daemon restart alongside new tasks", async () => {
  await withSessionDaemon(async f => {
    const session_id = "history-root"
    await f.snapshot("session.create", { session_id })
    const gather = async (name: string) => {
      const task = { task: `inspect ${name}`, name }
      const end = await f.request("prompt.submit", { text: `!await rlm.gather([${JSON.stringify(task)}])` }, "ptc.exec_end")
      expect(end.payload.ok).toBe(true)
    }
    const tree = () => f.replay.findLast(event => event.type === "rlm.tree_update" && event.session_id === session_id)?.payload.nodes as RlmNode[]
    const attach = async () => {
      f.replay.length = 0
      await f.request("session.attach", { session_id }, "bg.task_update")
      return tree()
    }
    await gather("first")
    const first = tree()[0]!
    expect(first).toMatchObject({ parent_session_id: session_id, name: "first", task: "inspect first", status: "done",
      result: "answer: inspect first", logs: ["[llm.text_done] answer: inspect first"] })
    expect(await attach()).toEqual([first])
    await f.restart()
    const manager = async () => (await f.request("session.list", { view: "manager", scope: "workspace" }, "session.list_result")).payload.sessions
    await f.snapshot("session.create", { session_id: "browser-origin" })
    const rows = await manager()
    expect(rows).toContainEqual(expect.objectContaining({ id: "browser-origin", status: "idle" }))
    expect(rows).toContainEqual(expect.objectContaining({ id: session_id, status: "inactive", children: [
      expect.objectContaining({ session_id: first.session_id, parent_session_id: session_id, name: "first", status: "done" }),
    ] }))
    expect((await manager()).find((row: { id: string }) => row.id === session_id).status).toBe("inactive")
    await f.request("session.rename", { session_id, title: "Renamed from browser" }, "session.renamed")
    expect((await f.request("session.info", {}, "session.info_result")).session_id).toBe("browser-origin")
    await f.restart()
    expect(await manager()).toContainEqual(expect.objectContaining({ id: session_id, title: "Renamed from browser", status: "inactive" }))
    expect(await attach()).toEqual([first])
    await gather("second")
    const both = tree()
    expect(both).toHaveLength(2)
    expect(both[0]).toEqual(first)
    expect(both[1]).toMatchObject({ name: "second", status: "done", logs: ["[llm.text_done] answer: inspect second"] })
    expect(both[1]!.id).not.toBe(first.id)
    expect(both[1]!.session_id).not.toBe(first.session_id)
    const child = await f.snapshot("session.attach", { session_id: first.session_id })
    expect(child.payload).toMatchObject({ parent_id: session_id, session_id: first.session_id })
  })
}, 20_000)
