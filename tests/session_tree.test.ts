import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("branch before or after an off-path turn without changing the source journal or workspace", async () => {
  await withSessionDaemon(async ({ undo, snapshot, home, ws, request, prompt, restart, modelInputs }) => {
    const attach = () => snapshot("session.attach", { session_id: "original" })
    const tree = () => request("session.tree", {}, "session.tree_result")
    const last = async () => (await request("session.copy", {}, "session.copied")).payload.text
    await snapshot("session.create", { session_id: "original" })
    expect((await tree()).payload.turns).toEqual([])
    await prompt("first")
    await prompt("abandoned")
    await undo()
    await prompt("alternative")
    await restart()
    await attach()
    const { turns, current_turn_id } = (await tree()).payload
    const [first, abandoned, alternative] = turns
    expect(turns).toHaveLength(3)
    expect(first).toMatchObject({ parent_turn_id: null, active: true })
    expect(abandoned).toMatchObject({ parent_turn_id: first.id, active: false })
    expect(alternative).toMatchObject({ parent_turn_id: first.id, active: true })
    expect(current_turn_id).toBe(alternative.id)
    writeFileSync(join(ws, "sentinel"), "manual edit after all turns")
    const source = join(home, "sessions/original.jsonl")
    const before = readFileSync(source, "utf8")
    expect((await request("session.tree", { turn_id: 999999 }, "error")).payload.message).toContain("UnknownTurn")
    expect((await request("session.fork", { turn_id: "bad" }, "error")).payload.message).toContain("ExpectedTurnId")
    const empty = await snapshot("session.fork", { turn_id: first.id })
    expect(empty.payload.turn_count).toBe(0)
    await attach()
    const prior = await snapshot("session.fork", { turn_id: abandoned.id, title: "before abandoned" })
    expect(prior.payload).toMatchObject({ title: "before abandoned", turn_count: 1 })
    expect(await last()).toBe("answer: first")
    await attach()
    const historical = await snapshot("session.tree", { turn_id: abandoned.id })
    expect(historical.session_id).not.toBe("original")
    expect(historical.payload).toMatchObject({ turn_count: 2, kernel_alive: false, redo_available: false })
    expect(await last()).toBe("answer: abandoned")
    await prompt("continue old thread")
    const history = modelInputs.at(-1)!.map(item => item.content)
    expect(history).toContain("answer: abandoned")
    expect(history).not.toContain("alternative")
    await attach()
    expect(await last()).toBe("answer: alternative")
    expect((await tree()).payload.current_turn_id).toBe(alternative.id)
    expect(readFileSync(source, "utf8")).toBe(before)
    expect(readFileSync(join(ws, "sentinel"), "utf8")).toBe("manual edit after all turns")
  })
}, 30_000)
