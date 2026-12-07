import { expect, test } from "bun:test"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import type { RlmNode } from "../src/client/protocol"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("attaching to legacy child journals restores nested history with completed, interrupted and unknown outcomes", async () => {
  await withSessionDaemon(async ({ home, ws, request }) => {
    const root = "legacy-root"
    const child = "legacy-child"
    const grandchild = "legacy-grandchild"
    const unfinished = "legacy-unfinished"
    const created = 1_720_000_000_000
    const header = (id: string, parent_id: string | null, rlm_depth: number) => ({
      type: "session", id, created_at_ms: created, workspace: ws, parent_id, rlm_depth,
    })
    writeFileSync(join(home, "sessions", `${root}.jsonl`), JSON.stringify(header(root, null, 0)) + "\n")

    function writeChild(id: string, parent: string, depth: number, entries: Record<string, unknown>[]) {
      const dir = join(home, "session-artifacts", parent, "rlm")
      mkdirSync(dir, { recursive: true })
      const rows = [header(id, parent, depth), ...entries.map(({ type, ...fields }, index) => ({
        type, id: index + 1, parent_id: index || null, ts_ms: created + index + 1, ...fields,
      }))]
      writeFileSync(join(dir, `${id}.jsonl`), rows.map(row => JSON.stringify(row)).join("\n") + "\n")
    }
    const event = (event: string, payload: Record<string, unknown>) => ({ type: "event", event, payload })
    const message = (role: string, content: string) => ({ type: "item", item: { role, content } })
    const task = "Read the old child journal"
    const answer = "Completed the legacy review"
    const nestedTask = "Inspect the nested journal"
    const code = "print('nested progress')"
    writeChild(child, root, 1, [
      event("user.message", { text: task }), message("user", task),
      message("assistant", answer), event("llm.text_done", { text: answer }),
    ])
    writeChild(grandchild, child, 2, [
      event("user.message", { text: nestedTask }), message("user", nestedTask),
      event("ptc.exec_start", { id: "cell-1", code }),
      event("ptc.exec_end", { id: "cell-1", ok: true, stdout: "nested progress\n", stderr: "" }),
      event("system.notice", { text: "Interrupted by user." }),
    ])

    const pendingTask = "Inspect the remaining files"
    const progress = "I will check the remaining files."
    writeChild(unfinished, root, 1, [
      event("user.message", { text: pendingTask }), message("user", pendingTask),
      message("assistant", progress), event("llm.text_done", { text: progress }),
      { type: "item", item: { type: "function_call", name: "python_repl", call_id: "call-2", arguments: '{"code":"print(2)"}' } },
    ])

    // A daemon can exit after creating a child file but before writing its header.
    writeFileSync(join(home, "session-artifacts", root, "rlm", "never-started.jsonl"), "")
    const tree = await request("session.attach", { session_id: root }, "rlm.tree_update")
    expect(tree.session_id).toBe(root)
    const nodes: RlmNode[] = tree.payload.nodes
    expect(nodes).toHaveLength(3)
    expect(nodes.find(node => node.session_id === child)).toMatchObject({
      parent_session_id: root, task, status: "done", result: answer,
      logs: [`[llm.text_done] ${answer}`],
    })
    expect(nodes.find(node => node.session_id === grandchild)).toMatchObject({
      parent_session_id: child, task: nestedTask, status: "killed",
      logs: [`[ptc.exec_start] ${code}`, "[ptc.exec_end] ok"],
    })
    expect(nodes.find(node => node.session_id === unfinished)).toMatchObject({
      parent_session_id: root, task: pendingTask, status: "unknown", result: "", logs: [`[llm.text_done] ${progress}`],
    })
  })
})
