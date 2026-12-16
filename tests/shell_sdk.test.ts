import { expect, test } from "bun:test"
import { existsSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

async function ready(f: Fixture) {
  const deadline = Date.now() + 10_000
  while ((await f.snapshot("session.inspect")).payload.busy) {
    if (Date.now() > deadline) throw Error("session did not become idle")
    await Bun.sleep(25)
  }
}

async function cell(f: Fixture, code: string) {
  const end = await f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")
  await ready(f)
  return end.payload
}

test("rlm.bash runs Bash, yields a live snapshot and wakes the owner only for an unconsumed completion", async () => {
  await withSessionDaemon(async f => {
    const session = await f.snapshot("session.create", { session_id: "shell-owner" })
    const sandbox = session.payload.sandbox !== "unavailable"
    if (!sandbox) await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    const launch = await cell(f, String.raw`import os
r = await rlm.bash("items=(first last); echo \"$" + "{items[1]}\"; echo err >&2; exit 7")
assert not r.running and r.output == "last\nerr\n" and r.exit_code == 7
os.environ["PYLON_BASH_AWAIT_TIMEOUT_MS"] = "80"
snap = await rlm.bash("printf before; sleep 0.6; echo after; exit 3")
assert snap.running and snap.poll() is None
print(snap.handle.pid)`)
    expect(launch.ok, launch.error).toBe(true)
    expect(f.replay.filter(e => e.type === "host.call" && e.payload.tool === "sh.start")).toHaveLength(2)
    const deadline = Date.now() + 20_000
    while (f.modelInputs.length === 0 && Date.now() < deadline) await Bun.sleep(25)
    expect(f.modelInputs).toHaveLength(1)
    expect(f.modelInputs[0]!.at(-1)?.content).toContain("rlm.inbox.read()")
    expect(f.modelInputs[0]!.at(-1)?.content).not.toContain("beforeafter")
    await ready(f)
    const read = await cell(f, String.raw`assert (await rlm.inbox.count())["classes"] == {"bash-done": 1}
mail, = await rlm.inbox.read(inbox_class="bash-done", sender=str(snap.handle.pid))
assert "beforeafter" in mail["message"] and "exit 3" in mail["message"]
assert snap.exit_code == 3 and snap.tail(1) == "beforeafter"
assert (await snap).output == "beforeafter\n"
assert (await rlm.inbox.count())["count"] == 0`)
    expect(read.ok, read.error).toBe(true)
    const background = await cell(f, String.raw`import asyncio
from pathlib import Path
del os.environ["PYLON_BASH_AWAIT_TIMEOUT_MS"]
job = rlm.bash("echo foreground; (while ! test -f release; do sleep 0.05; done; echo later >&2) &")
try:
    foreground = await asyncio.wait_for(job, 3)
    assert foreground.output == "foreground\n" and job.running
finally:
    Path("release").touch()
async with asyncio.timeout(3):
    while job.running:
        await asyncio.sleep(0.025)
assert job.tail(1) == "later" and job.poll().output == "foreground\n"
assert (await rlm.inbox.count())["count"] == 0`)
    expect(background.ok, background.error).toBe(true)
    await f.request("mode.set", { mode: "plan" }, "mode.changed")
    const plan = await cell(f, 'assert (await rlm.bash("touch denied")).exit_code != 0')
    if (sandbox) expect(plan.ok, plan.error).toBe(true)
    else expect(plan.ok).toBe(false)
    expect(existsSync(join(f.ws, "denied"))).toBe(false)
  })
}, 45_000)

test("persistent Bash retains its process group and merged output across daemon restart, scoped to one session", async () => {
  await withSessionDaemon(async f => {
    const session_id = "durable-shell"
    await f.snapshot("session.create", { session_id })
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    const launch = await cell(f, String.raw`h = rlm.bash("echo start; for i in {1..150}; do if test -f finish; then echo done >&2; exit 13; fi; sleep 0.1; done; exit 8", persistent=True)
assert h.running
print(h.pid)`)
    expect(launch.ok, launch.error).toBe(true)
    const pid = Number(launch.stdout.trim())
    expect(pid).toBeGreaterThan(0)
    try {
      await f.restart()
      await f.snapshot("session.create", { session_id: "different-shell" })
      const other = await cell(f, "assert rlm.persistent_shells() == []")
      expect(other.ok, other.error).toBe(true)
      await f.snapshot("session.attach", { session_id })
      const lookup = await cell(f, `saved, = rlm.persistent_shells()
assert saved.pid == ${pid} and saved.running, saved
assert "start" in saved.output()`)
      expect(lookup.ok, lookup.error).toBe(true)
      const result = await cell(f, String.raw`from pathlib import Path
Path("finish").touch()
r = await saved
assert r.exit_code == 13 and r.output == "start\ndone\n", r
assert not saved.running and saved.tail(1) == "done"`)
      expect(result.ok, result.error).toBe(true)
      expect(f.modelInputs).toHaveLength(0)
      await f.restart()
      await f.snapshot("session.attach", { session_id })
      const completed = await cell(f, "assert rlm.persistent_shells() == []")
      expect(completed.ok, completed.error).toBe(true)
    } finally {
      writeFileSync(join(f.ws, "finish"), "")
    }
  })
}, 35_000)
