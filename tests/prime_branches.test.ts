import { expect, test } from "bun:test"
import { readFileSync, readdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type Entry = { id: number, parent_id: number | null, turn_id: number, label?: string, active: boolean, text: string }
const message = (id: string, parentId: string | null, role: string, content: string) =>
  ({ type: "message", id, parentId, message: { role, content } })
const label = (id: string, parentId: string, targetId: string, label: string | null) =>
  ({ type: "label", id, parentId, targetId, label })

function save(f: Pick<Fixture, "ws">, entries: object[], version = 3) {
  const path = join(f.ws, "prime tree.jsonl")
  const source = [{ type: "session", version, id: "foreign", cwd: f.ws }, ...entries]
    .map(row => JSON.stringify({ timestamp: "2026-01-01T00:00:00.000Z", ...row })).join("\n") + "\n"
  writeFileSync(path, source)
  return { path, source }
}

async function importTree(path: string, cwd: string, env: NodeJS.ProcessEnv) {
  const proc = Bun.spawn([cliBinary, "session", "import", path, "--all-branches"], {
    cwd, env, stdin: "ignore", stdout: "pipe", stderr: "pipe",
  })
  const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
  expect(code, err).toBe(0)
  return out.trim()
}

function navigation(f: Fixture) {
  const tree = async () => (await f.request("session.tree", {}, "session.tree_result")).payload as {
    entries: Entry[], current_turn_id: number, turns: { id: number, parent_turn_id: number | null, active: boolean }[]
  }
  const move = async (turn_id: number, action = "switch") => {
    const [result] = await Promise.all([
      f.request("session.tree", { action, turn_id }, "session.tree_switched"), f.waitForIdle(),
    ])
    expect(result.payload).toMatchObject({ changed: true, turn_id })
    return result.payload
  }
  const transcript = async () => (await f.request("session.copy", { scope: "all" }, "session.copied")).payload.text as string
  return { tree, move, transcript }
}

test("all Prime paths share completed turns, retain cross-branch labels and reopen at the selected leaf", async () => {
  await withSessionDaemon(async f => {
    const { tree, move, transcript } = navigation(f)
    const { path, source } = save(f, [
      message("base", null, "user", "before summary"),
      message("common", "base", "assistant", "shared reply"),
      message("left", "common", "user", "retained question"),
      message("right", "common", "user", "other question"),
      { type: "compaction", id: "c", parentId: "left", summary: "left summary", firstKeptEntryId: "left" },
      message("a", "c", "assistant", "left answer"),
      message("b", "right", "assistant", "right answer"),
      { type: "session_info", id: "info", parentId: "a", name: "Prime tree" },
      label("l1", "info", "b", "old"),
      label("l2", "l1", "b", "备选"),
      label("l3", "l2", "left", "kept"),
      label("l4", "l3", "c", "summary"),
      label("l5", "l4", "common", "remove"),
      label("l6", "l5", "common", null),
    ])
    await f.snapshot("session.create", { session_id: "original" })
    const sessions = () => readdirSync(join(f.home, "sessions")).filter(p => p.endsWith(".jsonl"))
    const count = sessions().length
    const opened = await f.snapshot("session.import", { path, all_branches: true })
    expect(opened.payload).toMatchObject({ title: "Prime tree", turn_count: 2, kernel_alive: false })
    expect(sessions()).toHaveLength(count + 1)
    const view = await tree()
    const base = view.entries.find(e => e.text === "before summary")!
    const shared = view.entries.filter(e => e.text === "shared reply")
    expect(shared).toHaveLength(1)
    expect(shared[0]!.label).toBeFalsy()
    const left = view.entries.find(e => e.label === "kept")!
    const right = view.entries.find(e => e.label === "备选")!
    expect(left).toMatchObject({ active: true, parent_id: shared[0]!.id, text: "retained question" })
    expect(right).toMatchObject({ active: false, text: "right answer" })
    expect(view.entries.find(e => e.label === "summary")).toMatchObject({ active: true, text: "left summary" })
    expect(view.turns).toHaveLength(3)
    expect(view.turns.filter(t => t.parent_turn_id === base.id)).toHaveLength(2)
    expect(view.current_turn_id).toBe(left.id)
    expect(await transcript()).not.toContain("other question")
    expect(f.modelInputs).toHaveLength(0)
    await move(right.turn_id)
    expect(await transcript()).toContain("right answer")
    expect(await transcript()).not.toContain("left summary")
    await f.restart()
    await f.snapshot("session.attach", { session_id: opened.session_id })
    expect((await tree()).entries.find(e => e.label === "备选")).toMatchObject({ active: true, id: right.id })
    await f.prompt("continue right")
    const rightHistory = JSON.stringify(f.modelInputs.at(-1))
    expect(rightHistory).toContain("shared reply")
    expect(rightHistory).toContain("right answer")
    expect(rightHistory).not.toContain("retained question")
    await move(left.id)
    await f.prompt("continue left")
    const leftHistory = JSON.stringify(f.modelInputs.at(-1))
    for (const text of ["left summary", "retained question", "left answer"]) expect(leftHistory).toContain(text)
    for (const text of ["before summary", "shared reply", "right answer", "continue right", "备选"]) expect(leftHistory).not.toContain(text)
    expect(readFileSync(path, "utf8")).toBe(source)
  })
}, 30_000)

test("CLI imports v2 sibling answers as independently navigable turns, even with the active cursor on an ancestor", async () => {
  await withSessionDaemon(async f => {
    const { tree, move, transcript } = navigation(f)
    const { path } = save(f, [
      message("u", null, "user", "same question"),
      message("a", "u", "assistant", "first reply"),
      message("b", "u", "assistant", "second reply"),
      label("l", "u", "a", "first"),
    ], 2)
    const session_id = await importTree(path, f.ws, {
      ...process.env, HOME: join(f.home, ".."), PYLON_HOME: f.home, PYLON_SOCK: join(f.home, "../daemon.sock"), PYLON_DAEMON_BIN: f.bin,
    })
    await f.snapshot("session.attach", { session_id })
    const view = await tree()
    expect(view.turns).toHaveLength(3)
    expect(await transcript()).not.toContain("reply")
    const first = view.entries.find(e => e.label === "first")!
    const second = view.entries.find(e => e.text === "second reply")!
    expect(first.turn_id).not.toBe(second.turn_id)
    await move(first.turn_id)
    expect(await transcript()).toContain("first reply")
    expect(await transcript()).not.toContain("second reply")
    await move(second.turn_id)
    expect((await transcript()).match(/same question/g)).toHaveLength(1)
    expect(await transcript()).not.toContain("first reply")
    expect((await move(first.turn_id, "edit")).editor_text).toBe("same question")
    expect(f.modelInputs).toHaveLength(0)
    await f.snapshot("session.import", { path, branch_id: "b" })
    expect((await tree()).turns).toHaveLength(1)
    expect(await transcript()).toContain("second reply")
    expect(await transcript()).not.toContain("first reply")
  })
}, 30_000)

test("Prime RPC navigates an imported sibling reply by its labeled local entry ID", async () => {
  await isolated(async f => {
    const { path } = save(f, [
      message("u", null, "user", "choose"),
      message("a", "u", "assistant", "left"),
      message("b", "u", "assistant", "right"),
      label("l", "b", "a", "alternative"),
    ])
    const c = f.connect(["rpc", "--prime", "--daemon"])
    const before = (await c.request("get_state")).data.sessionId
    const options = { inputPath: path, allBranches: true }
    await c.request("import_jsonl", { ...options, branchId: "a" }, false)
    await c.request("import_jsonl", { ...options, listBranches: true }, false)
    expect((await c.request("get_state")).data.sessionId).toBe(before)
    expect((await c.request("import_jsonl", options)).data).toEqual({ cancelled: false })
    const id = (await c.request("get_state")).data.sessionId
    expect(id).not.toBe(before)
    const history = async () => (await c.request("get_messages")).data.messages.map((m: Frame) => m.content[0].text)
    expect(await history()).toEqual(["choose", "right"])
    const { flatNodes } = (await c.request("get_session_tree")).data
    const target = flatNodes.find((n: Frame) => n.label === "alternative").entry
    expect(target.message.content).toBe("left")
    expect((await c.request("navigate_tree", { targetId: target.id })).data).toEqual({ cancelled: false })
    expect(await history()).toEqual(["choose", "left"])
    expect((await c.request("get_state")).data.sessionId).toBe(id)
    expect(f.calls).toHaveLength(0)
  })
}, 30_000)

test("full import rejects unmappable or conflicting paths before publishing a session", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "original" })
    const sessions = () => readdirSync(join(f.home, "sessions")).sort()
    const before = sessions()
    const good = message("ok", null, "user", "still selectable")
    const invalid = { type: "model_change", id: "meta", parentId: null }
    const { path } = save(f, [invalid, good])
    const failure = async (extra = {}) => (await f.request("session.import", { path, all_branches: true, ...extra }, "error")).payload.message
    expect(await failure()).toContain("UnmappablePrimeBranch")
    expect(await failure({ branch_id: "ok" })).toContain("AllBranchesOnlyForFreshCopy")
    expect(await failure({ resume: true })).toContain("AllBranchesOnlyForFreshCopy")
    expect(await failure({ list_branches: true })).toContain("ListBranchesOnly")
    save(f, [good, { ...invalid, parentId: "ok" }, { ...invalid, id: "meta2", parentId: "ok" }])
    expect(await failure()).toContain("IndistinguishablePrimeBranches")
    save(f, [message("bad", null, "unknown", "invalid inactive branch"), good])
    expect(await failure()).toContain("UnsupportedPrimeMessageRole")
    save(f, [good, message("sibling", null, "user", "different root"),
      { type: "compaction", id: "c", parentId: "sibling", firstKeptEntryId: "ok", summary: "wrong path" }])
    expect(await failure()).toContain("InvalidCompaction")
    save(f, [good], 1)
    expect(await failure()).toContain("ExpectedPrimeV2OrV3")
    expect(sessions()).toEqual(before)
    expect(f.modelInputs).toHaveLength(0)
  })
}, 30_000)
