import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("undo preserves editor saves during a read-only shell and restores the full turn only on request", async () => {
  await withSessionDaemon(async ({ snapshot, request, ws, replay }) => {
    await snapshot("session.create", { session_id: "shell-rewind" })
    const existing = join(ws, "existing")
    const created = join(ws, "editor-created")
    writeFileSync(existing, "before")
    await request("shell.exec", { command: "while [ ! -e editor-created ]; do sleep 0.05; done; cat existing" }, "shell.exec_start")
    writeFileSync(existing, "edited")
    writeFileSync(created, "new")
    await until(() => replay.at(-1)?.payload.state === "idle")
    const undo = await request("session.undo", {}, "session.restore_result")
    expect(undo.payload.files).toMatchObject({ restored: [], deleted: [] })
    expect(readFileSync(existing, "utf8")).toBe("edited")
    expect(readFileSync(created, "utf8")).toBe("new")
    await until(() => replay.at(-1)?.payload.state === "idle")
    await request("session.redo", {}, "session.restore_result")
    await until(() => replay.at(-1)?.payload.state === "idle")
    const full = await request("session.undo", { include_unattributed: true }, "session.restore_result")
    expect(full.payload.files).toMatchObject({ restored: ["existing"], deleted: ["editor-created"] })
    expect(readFileSync(existing, "utf8")).toBe("before")
    expect(existsSync(created)).toBe(false)
  })
}, 30_000)

test("native and SDK writes survive restart as attributed paths, and redo conflicts can be retried", async () => {
  await withSessionDaemon(async ({ snapshot, request, ws, replay, restart }) => {
    const id = "mixed-rewind"
    await snapshot("session.create", { session_id: id })
    await request("mode.set", { mode: "auto_edit" }, "mode.changed")
    for (const name of ["existing", "changed-after-write", "broken-chain"]) writeFileSync(join(ws, name), "original")
    const code = [
      "from pathlib import Path",
      "import time",
      "with open('existing', 'w') as f: f.write('native')",
      "Path('from-pathlib').write_bytes(b'bytes')",
      "open('changed-after-write', 'w').write('first')",
      "open('broken-chain', 'w').write('first')",
      "fs.write('from-sdk', 'sdk')",
      "sh.run('echo shell > from-shell')",
      "print('waiting-for-editor')",
      "while not Path('editor-new').exists(): time.sleep(0.01)",
      "open('broken-chain', 'w').write('second')",
    ].join("\n")
    await request("prompt.submit", { text: "!" + code }, "ptc.exec_start")
    await until(() => replay.some(e => e.type === "ptc.stdout_delta" && String(e.payload.chunk).includes("waiting-for-editor")))
    writeFileSync(join(ws, "changed-after-write"), "manual save")
    writeFileSync(join(ws, "broken-chain"), "manual middle")
    writeFileSync(join(ws, "editor-new"), "manual")
    await until(() => replay.at(-1)?.payload.state === "idle")
    await restart()
    await snapshot("session.attach", { session_id: id })
    const undo = await request("session.undo", {}, "session.restore_result")
    expect(undo.payload.files.restored).toEqual(["existing"])
    expect(undo.payload.files.deleted.sort()).toEqual(["from-pathlib", "from-sdk"])
    expect(readFileSync(join(ws, "existing"), "utf8")).toBe("original")
    expect(readFileSync(join(ws, "changed-after-write"), "utf8")).toBe("manual save")
    expect(readFileSync(join(ws, "broken-chain"), "utf8")).toBe("second")
    expect(readFileSync(join(ws, "editor-new"), "utf8")).toBe("manual")
    expect(readFileSync(join(ws, "from-shell"), "utf8")).toBe("shell\n")
    await until(() => replay.at(-1)?.payload.state === "idle")
    writeFileSync(join(ws, "existing"), "conflict")
    expect((await request("session.redo", {}, "error")).payload.message).toContain("Resolve")
    await until(() => replay.at(-1)?.payload.state === "idle")
    expect(existsSync(join(ws, "from-sdk"))).toBe(false)
    expect((await request("turn.list", {}, "turn.list_result")).payload.redo_available).toBe(true)
    writeFileSync(join(ws, "existing"), "original")
    const redo = await request("session.redo", {}, "session.restore_result")
    expect(redo.payload.files.restored.sort()).toEqual(["existing", "from-pathlib", "from-sdk"])
    await until(() => replay.at(-1)?.payload.state === "idle")
    const full = await request("session.undo", { include_unattributed: true }, "session.restore_result")
    expect(full.payload.files.deleted).toContain("from-shell")
    expect(full.payload.files.deleted).toContain("editor-new")
  })
}, 35_000)

test("full undo refuses to overwrite a newly ignored file before deleting anything", async () => {
  await withSessionDaemon(async ({ snapshot, request, ws, replay }) => {
    await snapshot("session.create", { session_id: "ignored" })
    const file = join(ws, "local.config")
    writeFileSync(file, "before")
    await request("shell.exec", { command: "rm local.config; echo local.config > .gitignore" }, "shell.exec_start")
    await until(() => replay.at(-1)?.payload.state === "idle")
    writeFileSync(file, "editor")
    const error = await request("session.undo", { include_unattributed: true }, "error")
    expect(error.payload.message).toContain("Undo stopped")
    expect(readFileSync(file, "utf8")).toBe("editor")
    expect(existsSync(join(ws, ".gitignore"))).toBe(true)
  })
}, 30_000)

test("pending undo preserves offline edits and can finish a partially applied restore on retry", async () => {
  await withSessionDaemon(async ({ snapshot, request, home, restart, ws, replay }) => {
    const session_id = "recover-undo"
    await snapshot("session.create", { session_id })
    const file = join(ws, "note")
    const other = join(ws, "other")
    writeFileSync(file, "before")
    writeFileSync(other, "before")
    await request("shell.exec", { command: "printf agent > note; printf agent > other" }, "shell.exec_start")
    await until(() => replay.at(-1)?.payload.state === "idle")
    const undo = await request("session.undo", { include_unattributed: true }, "session.restore_result")
    await until(() => replay.at(-1)?.payload.state === "idle")
    const artifacts = join(home, "session-artifacts", session_id)
    mkdirSync(artifacts, { recursive: true })
    const pending = join(artifacts, "pending.json")
    writeFileSync(pending, JSON.stringify({ entry: undo.payload.entry_id, op: "undo" }))
    writeFileSync(file, "offline edit")
    writeFileSync(other, "agent")
    await restart("SIGKILL")
    await snapshot("session.attach", { session_id })
    await until(() => replay.some(e => e.type === "system.notice" && String(e.payload.text).includes("File recovery stopped")))
    expect(readFileSync(file, "utf8")).toBe("offline edit")
    expect(readFileSync(other, "utf8")).toBe("agent")
    expect(existsSync(pending)).toBe(true)
    writeFileSync(file, "before")
    await restart("SIGKILL")
    await snapshot("session.attach", { session_id })
    expect(readFileSync(other, "utf8")).toBe("before")
    expect(existsSync(pending)).toBe(false)
  })
}, 30_000)

async function until(check: () => boolean | undefined) {
  const deadline = Date.now() + 10_000
  while (!check()) {
    if (Date.now() >= deadline) throw Error("Timed out waiting for daemon event")
    await Bun.sleep(10)
  }
}
