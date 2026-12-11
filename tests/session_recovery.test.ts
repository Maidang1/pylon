import { expect, test } from "bun:test"
import { execFileSync } from "node:child_process"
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

test("empty and nonempty review results are durable and preserve redo across restart", async () => {
  await withSessionDaemon(async ({ ws, snapshot, prompt, undo, request, restart }) => {
    execFileSync("git", ["init", "-q"], { cwd: ws })
    const session_id = "review-redo"
    await snapshot("session.create", { session_id })
    await prompt("remember this turn")
    await undo()
    expect((await request("review.run", { target: "uncommitted" }, "review.result")).payload.findings).toEqual([])
    const turns = () => request("turn.list", {}, "turn.list_result")
    expect((await turns()).payload.redo_available).toBe(true)
    writeFileSync(join(ws, "change"), "review this\n")
    // Receiving the durable result precedes the final idle status by one frame.
    while ((await snapshot("session.inspect")).payload.busy) await Bun.sleep(10)
    const reviewed = await request("review.run", { target: "uncommitted" }, "review.result")
    expect(reviewed.payload.findings).toHaveLength(1)
    expect((await turns()).payload.redo_available).toBe(true)
    await restart()
    const trace = await request("session.trace", { session_id }, "session.trace_result")
    const results = trace.payload.entries.filter((row: { event?: string }) => row.event === "review.result")
    expect(results.map((row: { payload: { findings: unknown[] } }) => row.payload.findings)).toEqual([[], reviewed.payload.findings])
    await snapshot("session.attach", { session_id })
    expect((await turns()).payload.redo_available).toBe(true)
    await request("session.redo", {}, "session.restore_result")
    expect((await turns()).payload.items).toHaveLength(1)
  })
}, 30_000)
