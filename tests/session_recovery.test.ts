import { expect, test } from "bun:test"
import { existsSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("only omitted undo targets select the latest turn", async () => {
  await withSessionDaemon(async ({ snapshot, prompt, undo, request, home }) => {
    await snapshot("session.create", { session_id: "rewind" })
    await prompt("first")
    await prompt("second")
    const turns = () => request("turn.list", {}, "turn.list_result").then(e => e.payload.items)
    const [second, first] = await turns()
    const path = join(home, "sessions", "rewind.jsonl")
    const journal = readFileSync(path, "utf8")
    for (const target of [null, false, 0, -1, "2", 1.5, 999999]) {
      const e = await request("session.undo", { turn_id: target, kill_bg: true }, "error")
      expect(e.session_id).toBe("rewind")
      expect(e.payload.message).toMatch(/turn_id|active path/)
    }
    expect(readFileSync(path, "utf8")).toBe(journal)
    await undo()
    expect(await turns()).toEqual([first])
    expect((await request("session.undo", { turn_id: second.id }, "error")).payload.message).toContain("active path")
    await request("session.undo", { turn_id: first.id, restore_files: false }, "session.restore_result")
    expect(await turns()).toEqual([])
  })
}, 30_000)

test("a restarted daemon reconciles an advanced journal and reloads inherited mode", async () => {
  await withSessionDaemon(async ({ home, snapshot, request, restart, prompt }) => {
    await snapshot("session.create", { session_id: "source" })
    await request("mode.set", { mode: "plan" }, "mode.changed")
    expect((await snapshot("session.create", { session_id: "inherited" })).payload.mode).toBe("plan")
    expect(existsSync(join(home, "sessions", "inherited.jsonl"))).toBe(false)
    await request("session.rename", { title: "Before" }, "session.renamed")
    const index = join(home, "sessions", "index.json")
    const old = readFileSync(index)
    await prompt("searchable first prompt")
    await request("session.rename", { title: "After" }, "session.renamed")
    writeFileSync(index, old)
    await restart("SIGKILL")
    const list = await request("session.list", { query: "searchable" }, "session.list_result")
    expect(list.payload.sessions).toHaveLength(1)
    expect(list.payload.sessions[0]).toMatchObject({ id: "inherited", title: "After", turn_count: 1, mode: "plan" })
    expect((await snapshot("session.attach", { session_id: "inherited" })).payload.mode).toBe("plan")
    expect(JSON.parse(readFileSync(index, "utf8")).sessions.find((s: {id: string}) => s.id === "inherited").title).toBe("After")
  })
}, 30_000)
