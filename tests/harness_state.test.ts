import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { DaemonClient } from "./helpers/daemon-client"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

async function cell(f: Fixture, code: string, ok = true) {
  const [, end] = await Promise.all([
    f.waitForIdle(),
    f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end"),
  ])
  expect(end.payload.ok, String(end.payload.error)).toBe(ok)
  return end.payload
}

const read = (file: string) => JSON.parse(readFileSync(file, "utf8"))

test("kernel injects one live harness, separates session from user state and persists both across restart", async () => {
  await withSessionDaemon(async f => {
    const { home, ws, request, snapshot } = f
    const session_id = "harness-one"
    const local = join(home, "session-artifacts", session_id, "harness", "harness_state.json")
    const shared = join(home, "harness", "harness_state.json")
    mkdirSync(join(ws, ".pylon"), { recursive: true })
    writeFileSync(join(ws, ".pylon", "settings.json"), '{"harnessRefinements":false}')
    await snapshot("session.create", { session_id })
    await request("mode.set", { mode: "full_access" }, "mode.changed")
    await cell(f, `import os
from pathlib import Path
assert rlm.harness is harness is rlm.get_harness_state() is get_harness_state()
assert os.environ["RLM_SESSION_ID"] == "harness-one"
assert Path(os.environ["RLM_SESSION_DIR"]) / "harness" == harness.file_path.parent
assert get_harness_state(os.environ["RLM_HARNESS_STATE_DIR"]) is harness
g = rlm.get_harness_state(global_=True)
assert g is get_harness_state(**{"global": True})
assert g.file_path == Path(os.environ["PYLON_HOME"]) / "harness" / "harness_state.json"
assert g.file_path.parent == Path(os.environ["RLM_GLOBAL_HARNESS_STATE_DIR"])
assert harness.get("memory", "same") is None
os.environ["RLM_HARNESS_STATE_DIR"] = str(g.file_path.parent)
try:
    get_harness_state(g.file_path.parent)
    raise AssertionError("accepted a foreign state dir")
except ValueError:
    pass
entry = rlm.harness.create_memory(title="Local", content="会话专属记录", id="same")
assert rlm.get_harness_state().entries["memory"]["same"] == entry
rlm.harness.create_memory(title="User", content="USER-SHARED", id="same", global_=True)
assert harness.get("memory", "local:same").scope == "local"
assert harness.get("memory", "global:same") == g.get("memory", "same")
assert harness.search("会话专属", "memory") == [entry]
assert g.search("会话专属") == []
assert harness.snapshot()["entries"]["memory"]["same"]["content"] == "会话专属记录"`)
    for (const [file, scope, title, content] of [[local, "local", "Local", "会话专属记录"], [shared, "global", "User", "USER-SHARED"]] as const) {
      const state = read(file)
      expect(state.schema).toBe(1)
      expect(state.entries.memory.same).toEqual({
        id: "same", kind: "memory", title, content, path: "general", scope, source: "agent",
        reference: {}, arguments: {}, metadata: {}, version: 1, created_at: expect.any(String), updated_at: expect.any(String),
      })
    }
    await cell(f, `assert harness.update_memory("same", "Local", "Updated", path="build").version == 2
assert harness.upsert("memory", "Local", "Updated again", id="same").version == 3
harness.create_prompt_note("Notes", "USE-CACHE-FIXTURE", id="note")
harness.create_subagent("Lint", "Check only changed files", id="lint")
harness.create_skill("Root", "Square root", id="sqrt", reference={"type":"python","import":"math","callable":"sqrt"})
assert harness.update_skill("sqrt", "Root", "Use sqrt").reference["callable"] == "sqrt"
assert harness.delete_skill("sqrt") and not harness.delete_skill("sqrt")
event = harness.record_refinement("observed", "Checked fixture", evidence="logs", outcome="passed")
assert harness.refinements[-1] == event
assert "[local:note]" in harness.overview()
assert g.entries["memory"]["same"].version == 1`)
    expect(read(local).entries.memory.same.path).toBe("build")
    expect(read(local).refinements.at(-1).outcome).toBe("passed")
    expect((await request("prompt.inspect", {}, "prompt.instructions")).payload.text).toContain("USE-CACHE-FIXTURE")
    const other = join(home, "../other-project")
    mkdirSync(other)
    const second = new DaemonClient({ socketPath: join(home, "../daemon.sock"), workspace: other, homeDir: home })
    try {
      await second.connect()
      const created = second.waitForEvent(e => e.type === "session.snapshot" && e.session_id === "other-project")
      second.send("session.create", { session_id: "other-project" })
      await created
      const inspecting = second.waitForEvent(e => e.type === "prompt.instructions")
      second.send("prompt.inspect", {})
      const text = (await inspecting).payload.text
      expect(text).toContain("USER-SHARED")
      expect(text).not.toContain("USE-CACHE-FIXTURE")
      expect(text).not.toContain("Updated again")
    } finally { second.close() }
    await f.restart()
    await snapshot("session.attach", { session_id })
    await cell(f, `assert harness.get("memory", "same").version == 3
assert get_harness_state(global_=True).entries["memory"]["same"].version == 1`)
    await snapshot("session.create", { session_id: "harness-two" })
    await cell(f, `assert harness.list() == [] and harness.refinements == []
assert harness.get("memory", "same") is None
assert harness.get("memory", "same", **{"global": True}).content == "USER-SHARED"`)
    expect((await request("prompt.inspect", {}, "prompt.instructions")).payload.text).not.toContain("USE-CACHE-FIXTURE")
    expect(existsSync(join(home, "session-artifacts", "harness-two", "harness", "harness_state.json"))).toBe(false)
    expect(existsSync(join(ws, ".pylon", "harness"))).toBe(false)
    const rows = (await request("refine.history", {}, "refine.revisions")).payload.revisions as { scope: string; id: string }[]
    expect(rows.map(r => r.scope)).toEqual(["global"])
    await request("refine.rollback", { id: rows[0]!.id }, "refine.revisions")
    await cell(f, 'assert harness.get("memory", "global:same") is None')
    expect(read(local).entries.memory.same.version).toBe(3)
  })
}, 45_000)

test("plan mode blocks SDK mutation and the user harness switch disables reads, writes and injection", async () => {
  await withSessionDaemon(async f => {
    const { home, ws, request, snapshot } = f
    await snapshot("session.create", { session_id: "harness-policy" })
    await request("mode.set", { mode: "plan" }, "mode.changed")
    const denied = await cell(f, 'harness.create_memory("Plan", "forbidden", id="plan", global_=True)', false)
    expect(denied.error).toContain("plan")
    expect(existsSync(join(home, "harness", "harness_state.json"))).toBe(false)
    await request("mode.set", { mode: "full_access" }, "mode.changed")
    await cell(f, 'harness.create_prompt_note("One", "POLICY-NOTE", id="one")')
    mkdirSync(join(ws, ".pylon"), { recursive: true })
    writeFileSync(join(ws, ".pylon", "settings.json"), '{"harnessRefinements":true}')
    writeFileSync(join(home, "settings.json"), '{"harnessRefinements":false}')
    expect((await request("refine.run", {}, "error")).payload.message).toContain("disabled")
    const disabled = await request("prompt.inspect", {}, "prompt.instructions")
    expect(disabled.payload.text).not.toContain("POLICY-NOTE")
    expect(disabled.payload.text).not.toContain("Continual harness:")
    for (const code of ['rlm.get_harness_state()', 'harness.list("memory")', 'harness.delete_prompt_note("one")']) {
      expect((await cell(f, code, false)).error).toContain("HarnessRefinementsDisabled")
    }
    writeFileSync(join(home, "settings.json"), '{"harnessRefinements":true}')
    await cell(f, 'assert harness.get("prompt", "one").content == "POLICY-NOTE"')
  })
}, 30_000)

test("Factory resolves live harness roles before admission, including titles and explicit user scope", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "harness-factory" })
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    await f.request("factory.control", { action: "enable" }, "factory.activity")
    const path = join(f.ws, "MACHINE.md")
    const spec = { nodes: [{ id: "run", subagent: "Fixture reviewer" }] }
    const source = "---\nname: fixture-review\ndescription: Check test fixtures\n---\n```machine-spec\n" +
      JSON.stringify(spec) + "\n```\n"
    writeFileSync(path, source)
    const missing = await cell(f, 'await rlm.factory.run("./MACHINE.md")', false)
    expect(missing.error).toContain("unknown subagent")
    expect(f.modelInputs).toHaveLength(0)
    await cell(f, `harness.create_subagent("Fixture reviewer", "CHECK-LOCAL-FIXTURES", id="reviewer", metadata={"model":"mock", "thinking":"low"})
harness.create_subagent("Fixture reviewer", "CHECK-SHARED-FIXTURES", id="reviewer", global_=True)
assert rlm.factory.validate("./MACHINE.md")["states"] == ["run"]
report = await rlm.factory.run("./MACHINE.md")
assert report["status"] == "done", report`)
    expect(f.modelInputs[0]!.at(-1)?.content).toContain("CHECK-LOCAL-FIXTURES")
    expect(readFileSync(path, "utf8")).toBe(source)
    await cell(f, `dag = {"nodes": [{"id":"go", "subagent":"global:reviewer"}]}
factory_entry = harness.create_factory("Shared", "Shared role", id="shared", dag=dag)
assert "shared" in [e.id for e in harness.list("factory")]
assert (await rlm.factory.graph("shared"))["machine"]["order"] == ["go"]
job = await rlm.factory.run("shared")
assert harness.delete_subagent("reviewer", global_=True)
assert dag["nodes"][0]["subagent"] == "global:reviewer"
for _ in range(150):
    status = await rlm.factory.watch(job["run_id"], 0.1)
    if status["state"] not in ("running","stopping"):
        break
assert status["state"] == "done", status`)
    expect(f.modelInputs.some(rows => String(rows.at(-1)?.content).includes("CHECK-SHARED-FIXTURES"))).toBe(true)
  })
}, 45_000)

test("a frozen prompt receives one bounded digest ranked by the next user question", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "ranked-harness" })
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    await f.prompt("first turn")
    await cell(f, `for i in range(4):
    harness.create_memory("Alpha%d" % i, "unrelated fact", id="alpha%d" % i)
harness.create_memory("Zulu", "登录问题 " + "证据" * 170 + "FULL-TAIL", id="zulu", global_=True)
assert harness.get("memory", "global:zulu").content.endswith("FULL-TAIL")`)
    await f.prompt("请修复登录")
    const { payload } = await f.request("prompt.inspect", {}, "prompt.instructions")
    const text = String(payload.text)
    expect(text.split("Continual harness:")).toHaveLength(2)
    expect(text).toContain("[global:zulu]")
    expect(text).toContain("+2 more memory entries")
    expect(text).not.toContain("FULL-TAIL")
    expect(text).not.toContain("�")
  })
}, 30_000)
