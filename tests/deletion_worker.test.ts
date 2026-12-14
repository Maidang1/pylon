import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, realpathSync, symlinkSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const command = "delete_saved_session"
const daemon = ["rpc", "--prime", "--daemon"]

// Seed native journals before starting this fixture's daemon. Attaching to
// a saved root would load it for the lifetime of the daemon under test.
function journals(home: string, ws: string) {
  const dir = join(home, "sessions")
  const artifacts = (id: string) => join(home, "session-artifacts", id)
  const index = () => JSON.parse(readFileSync(join(dir, "index.json"), "utf8")).sessions as Frame[]
  function save(id: string, parents: string[] = [], archived = false, workspace = ws) {
    const parent = parents.at(-1)
    const file = join(parent ? join(artifacts(parent), "rlm") : dir, id + ".jsonl")
    mkdirSync(dirname(file), { recursive: true })
    const header = { type: "session", id, created_at_ms: 1000, workspace: realpathSync(workspace),
      parent_id: parent ?? null, rlm_depth: parents.length }
    const info = { type: "session_info", id: 1, parent_id: null, ts_ms: 1001, title: id, archived }
    writeFileSync(file, JSON.stringify(header) + "\n" + JSON.stringify(info) + "\n")
    return file
  }
  return { dir, artifacts, index, save }
}

test("delete_saved_session unlinks unloaded and archived roots, their descendants and catalog entries", async () => {
  await isolated(async ({ home, ws, connect }) => {
    const { save, index, artifacts } = journals(home, ws)
    const root = save("old")
    const child = save("child", ["old"])
    save("leaf", ["old", "child"])
    mkdirSync(artifacts("leaf"), { recursive: true })
    writeFileSync(join(artifacts("leaf"), "payload"), "temporary")
    const archived = save("archived", [], true)
    const sibling = save("older")
    const c = connect(daemon)
    const { sessionId: activeSessionId } = (await c.request("get_state")).data
    const list = async () => (await c.request("list_saved_sessions", { activeSessionId, scope: "current" })).data.sessions as Frame[]
    expect(index().find(row => row.id === "archived")?.archived).toBeTrue()
    const saved = (await list()).find(row => row.id === "old")!
    expect(saved.state.status).toBe("inactive")
    await c.request(command, { sessionPath: child }, false)
    expect((await c.request(command, { sessionPath: saved.path, activeSessionId })).data).toEqual({ ok: true, method: "unlink" })
    for (const path of [root, ...["old", "child", "leaf"].map(artifacts)]) expect(existsSync(path)).toBeFalse()
    expect((await list()).some(row => row.id === "old")).toBeFalse()
    expect((await c.request(command, { sessionPath: saved.path })).data).toEqual({ ok: false, error: "FileNotFound" })
    expect((await c.request(command, { sessionPath: archived })).data.ok).toBeTrue()
    expect(existsSync(archived)).toBeFalse()
    expect(index().some(row => row.id === "archived" || row.id === "old")).toBeFalse()
    expect(index().some(row => row.id === "older")).toBeTrue()
    expect(existsSync(sibling)).toBeTrue()
    expect((await c.request("get_state")).data.sessionId).toBe(activeSessionId)
  })
}, 30_000)

test("delete_saved_session refuses the selected root and any other loaded root without disrupting either", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(daemon)
    await c.request("set_session_name", { name: "still here" })
    const { sessionFile: sessionPath, sessionId } = (await c.request("get_state")).data
    const active = "Cannot delete the currently active session"
    expect((await c.request(command, { sessionPath }, false)).frame.error).toBe(active)
    await c.request("new_session")
    expect((await c.request(command, { sessionPath }, false)).frame.error).toBe(active)
    expect(existsSync(sessionPath)).toBeTrue()
    await c.request("switch_session", { sessionPath: sessionId })
    expect((await c.request("get_state")).data.sessionName).toBe("still here")
  })
}, 30_000)

test("delete_saved_session validates exact native paths and the whole tree before unlink", async () => {
  await isolated(async ({ home, ws, connect }) => {
    const { dir, artifacts, save, index } = journals(home, ws)
    const safe = save("safe")
    const linked = save("linked")
    const other = save("other", [], false, home)
    const mixed = save("mixed")
    const foreignChild = save("foreign", ["mixed"], false, home)
    const collision = save("collision")
    save("safe", ["collision"])
    const alias = join(dir, "alias.jsonl")
    symlinkSync(safe, alias)
    const outside = join(ws, "safe.jsonl")
    writeFileSync(outside, readFileSync(safe))
    const c = connect(daemon)
    await c.request("get_state")
    const invalid = join(dir, "wrong.jsonl")
    writeFileSync(invalid, readFileSync(safe))
    const archive = join(dir, "export.jsonl")
    writeFileSync(archive, '{"format":"pylon-session","id":"export"}\n')
    symlinkSync(ws, artifacts("linked"))
    const before = index()
    await c.request(command, {}, false)
    for (const sessionPath of [123, "", "safe", "safe.jsonl", dir + "/../sessions/safe.jsonl", outside,
      other, mixed, collision, alias, invalid, archive, linked, join(dir, "index.json")]) {
      await c.request(command, { sessionPath }, false)
    }
    for (const path of [safe, linked, other, mixed, foreignChild, collision, alias, outside, invalid, archive]) expect(existsSync(path)).toBeTrue()
    expect(index()).toEqual(before)
  })
}, 30_000)
