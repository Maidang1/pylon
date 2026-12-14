import { expect, test } from "bun:test"
import { writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
async function ownerIdle(f: Fixture) {
  const deadline = Date.now() + 10_000
  while ((await f.snapshot("session.inspect")).payload.busy) {
    if (Date.now() >= deadline) throw Error("Factory owner did not become idle")
    await Bun.sleep(25)
  }
}

async function cell(f: Fixture, text: string) {
  await ownerIdle(f)
  const end = await f.request("prompt.submit", { text: "!" + text }, "ptc.exec_end")
  await ownerIdle(f)
  expect(end.payload.error || end.payload.ok).toBe(true)
  return String(end.payload.stdout).trim()
}

test("Factory registered DAG survives restart and a deleted spec cannot change the admitted driver", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "workflow" })
    await f.request("factory.control", { action: "enable" }, "factory.activity")
    expect(await cell(f, `dag = {"nodes":[
  {"id":"first","subagent":{"prompt":"List items"},"outputs":[{"name":"summary","type":"text"}]},
  {"id":"last","subagent":{"prompt":"Review {summary}"},"inputs":[{"name":"summary","type":"text","from":"first.summary"}]}
]}
e = rlm.harness.create_factory("Check", "Summary", id="check", dag=dag)
dag["nodes"].clear()
print((await rlm.factory.graph(e.id))["machine"]["order"])`)).toBe("['first', 'last']")
    await f.restart()
    await f.snapshot("session.attach", { session_id: "workflow" })
    const id = await cell(f, `job = await rlm.factory.run("check", name="Verification")
assert rlm.harness.delete_factory("check")
print(job["run_id"])`)
    const deadline = Date.now() + 12_000
    while (!f.modelInputs.some(r => String(r.at(-1)?.content).includes("[agent-message]"))) {
      if (Date.now() > deadline) throw Error(JSON.stringify(f.modelInputs))
      await Bun.sleep(35)
    }
    await ownerIdle(f)
    const view = await f.request("factory.control", { action: "graph", run_id: id }, "factory.activity")
    expect(view.payload.runs[0]).toMatchObject({ state: "done", spec_id: "check", name: "Verification" })
    expect(view.payload.runs[0].spec).toBeUndefined()
    expect(f.modelInputs[1]!.at(-1)?.content).toContain("Review answer: List items")
    await f.restart()
    await f.snapshot("session.attach", { session_id: "workflow" })
    expect(await cell(f, `rid = "${id}"
g = await rlm.factory.graph(rid)
assert g["last_fired"][0]["from"] == "first"
assert len([e for e in g["events"] if e["stage"] == "arrived"]) == 2
assert not any(e["kind"]=="answer_captured" for e in (await rlm.factory.graph(rid, compact=True))["events"])
assert (await rlm.inbox.count())["classes"]["factory-progress"] == 1
msg, = await rlm.inbox.read(inbox_class="factory-progress", sender=rid)
assert "finished" in msg["message"]
seen = await rlm.factory.status(rid)
assert {e["stage"] for e in seen["events"]} == {"delivered","shown"}
assert seen["revision"] == g["revision"]
assert (await rlm.factory.graph())["runs"][0]["run_id"] == rid
print(seen["usage"]["spawns"])`)).toBe("2")
  })
}, 40_000)

test("Factory interrupt records the reason and resumes a dynamic Python node from its frozen definition", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "interrupt" })
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    await f.request("factory.control", { action: "enable" }, "factory.activity")
    writeFileSync(join(f.ws, "work.py"), `import time
from pathlib import Path
def gate(inputs):
    if not Path('again').exists():
        Path('again').touch()
        time.sleep(30)
    return {"ok": True}
`)
    expect(await cell(f, `import asyncio
from pathlib import Path
job = await rlm.factory.run_machine({"states":[{"id":"work","entry":True,
    "python":{"import":"work","callable":"gate"},"outputs":[{"name":"ok","type":"json"}]}]})
rid = job["run_id"]
async def settle():
    for _ in range(100):
        view = await rlm.factory.watch(rid, 0.1)
        if view["state"] not in ("running","stopping"):
            return view
    raise AssertionError("driver did not retire")
for _ in range(200):
    if Path('again').exists():
        break
    await asyncio.sleep(0.025)
assert Path('again').exists()
await rlm.factory.interrupt(rid, "operator hold")
stopped = await settle()
assert stopped["state"] == "stopped" and stopped["reason"] == "operator hold", stopped
await rlm.factory.resume(rid)
done = await settle()
assert done["state"] == "done" and done["attempt"] == 2, done
assert done["report"]["states"]["work"]["outputs"]["ok"]
events = done["events"]
assert any(e["kind"] == "interrupt" and e["detail"] == "operator hold" for e in events)
assert [e["seq"] for e in events] == list(range(1,len(events)+1))
print([e["milestone"] for e in events if e["kind"]=="milestone"])`)).toBe("['stopped', 'finished']")
  })
}, 35_000)
