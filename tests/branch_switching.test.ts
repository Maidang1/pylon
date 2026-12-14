import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

function branches({ request, waitForIdle }: Fixture) {
  async function move(turn_id: number, action = "switch") {
    const [event] = await Promise.all([
      request("session.tree", { action, turn_id }, "session.tree_switched"),
      waitForIdle(),
    ])
    expect(event.session_id).toBe("source")
    expect(event.payload).toMatchObject({ turn_id, kernel_reset: false, files_restored: false })
    return event.payload
  }
  const tree = async () => (await request("session.tree", {}, "session.tree_result")).payload
  const last = async () => (await request("session.copy", {}, "session.copied")).payload.text
  const redo = () => Promise.all([waitForIdle(), request("session.redo", {}, "session.restore_result")])
  return { move, tree, last, redo }
}

test("tree switches survive restart and preserve both branches across edit, undo, redo and independent copies", async () => {
  await withSessionDaemon(async f => {
    const { prompt, snapshot, request, undo, restart, replay, modelInputs, home, ws } = f
    const { move, tree, last, redo } = branches(f)
    const attach = () => snapshot("session.attach", { session_id: "source" })
    const journal = () => readFileSync(join(home, "sessions/source.jsonl"), "utf8")
    await snapshot("session.create", { session_id: "source" })
    await prompt("base")
    const original = "old path\n第二行 is absent from the label"
    await prompt(original)
    const [base, old] = (await tree()).turns
    const before = journal()
    expect((await move(old.id)).changed).toBe(false)
    for (const payload of [
      { action: "switch" }, { action: "switch", turn_id: 0 }, { action: "switch", turn_id: old.id + 1 },
      { action: "edit", turn_id: -1 }, { action: "unknown", turn_id: base.id },
    ]) expect((await request("session.tree", payload, "error")).payload.message).toBeTruthy()
    expect(journal()).toBe(before)
    expect(await move(old.id, "edit")).toMatchObject({ changed: true, current_turn_id: base.id, editor_text: original })
    expect(await last()).toBe("answer: base")
    await prompt("new path")
    const alternate = (await tree()).turns.at(-1)
    expect(alternate.parent_turn_id).toBe(base.id)
    expect(modelInputs.at(-1)!.map(i => i.content)).not.toContain(original)
    writeFileSync(join(ws, "note"), "manual edit")
    replay.length = 0
    expect((await move(old.id)).current_turn_id).toBe(old.id)
    expect(replay.filter(e => e.type === "session.attached").map(e => e.session_id)).toEqual(["source"])
    expect(replay.filter(e => e.type === "user.message").map(e => e.payload.text)).toEqual(["base", original])
    expect(journal().startsWith(before)).toBe(true)
    await restart()
    expect((await attach()).payload).toMatchObject({ turn_count: 2, redo_available: false })
    expect(await last()).toBe("answer: " + original)
    await prompt("continue original")
    const visible = modelInputs.at(-1)!.map(i => i.content)
    expect(visible).toContain(original)
    expect(visible).toContain("answer: " + original)
    expect(visible).not.toContain("new path")
    expect(visible).not.toContain("answer: new path")
    await undo()
    expect((await tree()).current_turn_id).toBe(old.id)
    expect((await move(old.id)).changed).toBe(false)
    await redo()
    expect(await last()).toBe("answer: continue original")
    await undo()
    await move(alternate.id)
    expect((await request("turn.list", {}, "turn.list_result")).payload.redo_available).toBe(false)
    expect(await last()).toBe("answer: new path")
    const fork = await snapshot("session.fork")
    expect(fork.session_id).not.toBe("source")
    expect(fork.payload.turn_count).toBe(2)
    expect(await last()).toBe("answer: new path")
    await attach()
    const copy = await snapshot("session.tree", { turn_id: old.id })
    expect(copy.session_id).not.toBe("source")
    expect(await last()).toBe("answer: " + original)
    await attach()
    expect((await tree()).current_turn_id).toBe(alternate.id)
    expect(readFileSync(join(ws, "note"), "utf8")).toBe("manual edit")
    await move(base.id, "edit")
    expect((await snapshot("session.inspect")).payload.turn_count).toBe(0)
    await move(old.id)
    expect(await last()).toBe("answer: " + original)
  })
}, 30_000)

test("switch keeps the live Python kernel, while undo can still use a revisited turn's own checkpoint", async () => {
  await withSessionDaemon(async f => {
    const { move, tree, redo } = branches(f)
    const python = async (code: string) => {
      const [result] = await Promise.all([
        f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end"),
        f.waitForIdle(),
      ])
      expect(result.payload.ok).toBe(true)
      return result.payload.stdout
    }
    await f.snapshot("session.create", { session_id: "source" })
    await python("marker = 11")
    await python("marker = 22")
    const [first, second] = (await tree()).turns
    await move(first.id)
    expect((await f.snapshot("session.inspect")).payload.kernel_alive).toBe(true)
    expect(await python("print(marker)\nmarker = 33")).toBe("22\n")
    await move(second.id)
    const hasDill = Bun.spawnSync(["python3", "-c", "import dill"], { stdout: "ignore", stderr: "ignore" }).exitCode === 0
    if (!hasDill) return
    expect((await f.request("turn.list", {}, "turn.list_result")).payload.items[0].has_kernel).toBe(true)
    await f.undo()
    expect((await tree()).current_turn_id).toBe(first.id)
    await redo()
    expect(await python("print(marker)")).toBe("33\n")
    await move(second.id)
    await f.undo()
    expect(await python("print(marker)")).toBe("11\n")
  })
}, 30_000)
