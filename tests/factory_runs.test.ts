import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

const header = `format = 1
name = "review"
version = 1
description = "Test a durable driver"
`
function machine(ws: string, body: string, prompt = "review the change") {
  const path = join(ws, ".pylon/machines/review")
  mkdirSync(path, { recursive: true })
  writeFileSync(join(path, "machine.toml"), header + body)
  writeFileSync(join(path, "agent.md"), prompt)
  return path
}

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
function control(f: Fixture) {
  const request = async (action: string, run_id?: string, path?: string) => {
    const result = await f.request("factory.control", { action, run_id, path }, "factory.activity")
    return result.payload.runs[0]
  }
  async function until(id: string, state: string) {
    const start = Date.now()
    for (;;) {
      const run = await request("graph", id)
      if (run.state === state) return run
      if (Date.now() - start > 10000 || run.state === "failed") throw Error(JSON.stringify(run))
      await Bun.sleep(40)
    }
  }
  return { request, until }
}

test("CLI driver survives disconnect and is inspectable from the SDK and daemon", async () => {
  await withSessionDaemon(async f => {
    machine(f.ws, `[params]
topic = { type = "text" }
[states.review]
entry = true
agent = { prompt = "agent.md" }
`, "Inspect {{topic}}")
    const cli = async (...args: string[]) => {
      const proc = Bun.spawn([cliBinary, "factory", ...args, "--json"], {
        cwd: f.ws, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 15000,
        env: { ...process.env, PYLON_DAEMON_BIN: f.bin, PYLON_HOME: f.home, PYLON_SOCK: join(f.home, "../daemon.sock") },
      })
      const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
      if (code !== 0) throw Error(err + out)
      return JSON.parse(out.trim().split("\n").at(-1)!)
    }
    const started = await cli("start", "review", "--params", '{"topic":"parser"}')
    expect(started).toMatchObject({ state: "running", attempt: 1 })
    const completed = await cli("watch", started.run_id)
    expect(completed).toMatchObject({ state: "done", dependencies: { review: [] } })
    expect(completed.report.states.review.result).toContain("answer: Inspect parser")
    expect((await cli("runs")).runs[0].run_id).toBe(started.run_id)
    expect((await cli("status", started.run_id)).session_id).toBe(started.session_id)
    expect((await cli("graph", started.run_id)).checkpoint).toBeUndefined()
    await f.snapshot("session.create", { session_id: "owner" })
    const exec = async (code: string) => {
      const [, end] = await Promise.all([f.waitForIdle(), f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")])
      expect(end.payload.error || end.payload.ok).toBe(true)
      return String(end.payload.stdout).trim()
    }
    await control(f).request("enable")
    const id = await exec(`a = await rlm.factory.start("review", params={"topic":"kernel"})
print(a["run_id"])`)
    // Terminal publication also wakes the owning session to announce the result.
    const notified = f.waitForIdle()
    await control(f).until(id, "done")
    await notified
    expect(f.modelInputs.some(items => String(items.at(-1)?.content).includes("[agent-message]"))).toBe(true)
    const result = await exec(`assert len(await rlm.factory.runs()) == 1
snap = await rlm.factory.watch(a["run_id"], 1, compact=True)
assert "result" not in snap["report"]["states"]["review"]
print((await rlm.factory.status(a["run_id"]))["state"])`)
    expect(result).toBe("done")
    await f.restart()
    expect((await control(f).request("graph", id)).state).toBe("done")
    const denied = await f.request("factory.control", { action: "resume", run_id: id }, "error")
    expect(denied.payload.message).toContain("FactoryRunComplete")
  })
}, 45000)

test("managed budget stop resumes only pending foreach items, including after a daemon restart", async () => {
  await withSessionDaemon(async f => {
    const path = machine(f.ws, `[run]
max_parallel = 1
max_children = 1
[states.prepare]
entry = true
kind = "python"
run = "nodes/work.py:prepare"
outputs = { files = "list[text]" }
next = "check"
[states.check]
agent = { prompt = "agent.md" }
inputs = { file = "prepare.files" }
foreach = { over = "file", max = 2 }
`, "Inspect {{file}}")
    mkdirSync(join(path, "nodes"))
    writeFileSync(join(path, "nodes/work.py"), `def prepare(inputs):
    with open("prepares", "a") as out:
        out.write("once")
    return {"files": ["a", "b"]}
`)
    const { request, until } = control(f)
    const owner = async () => {
      await f.snapshot("session.create")
      await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    }
    await owner()
    const first = await request("start", undefined, "review")
    const paused = await until(first.run_id, "paused")
    expect(paused.reason).toBe("run.max_children")
    expect(paused.report.states.check.instances[0].status).toBe("done")
    await f.restart()
    await owner()
    await request("resume", first.run_id)
    const done = await until(first.run_id, "done")
    expect(done.attempt).toBe(2)
    expect(done.session_id).not.toBe(first.session_id)
    expect(done.report.states.check.instances.map((r: { status: string }) => r.status)).toEqual(["done", "done"])
    expect(f.modelInputs.map(input => input.at(-1)?.content)).toEqual(["Inspect a", "Inspect b"])
    expect(readFileSync(join(f.ws, "prepares"), "utf8")).toBe("once")
  })
}, 35000)

test("explicit stop and daemon loss leave a resumable run, and a changed machine is rejected", async () => {
  await withSessionDaemon(async f => {
    const body = `[states.wait]
kind = "python"
entry = true
run = "nodes/work.py:wait"
`
    const path = machine(f.ws, body)
    mkdirSync(join(path, "nodes"))
    writeFileSync(join(path, "nodes/work.py"), `import time, pathlib
def wait(inputs):
    pathlib.Path("entered").touch()
    for _ in range(200):
        if pathlib.Path("ready").exists():
            break
        time.sleep(0.05)
    return {}
`)
    await f.snapshot("session.create", { session_id: "controller" })
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    const { request, until } = control(f)
    const { run_id } = await request("start", undefined, "review")
    const start = Date.now()
    while (!existsSync(join(f.ws, "entered"))) {
      if (Date.now() - start > 6000) throw Error(JSON.stringify(await request("graph", run_id)))
      await Bun.sleep(30)
    }
    const refused = await f.request("factory.control", { action: "disable" }, "error")
    expect(refused.payload.message).toContain("StopActiveFactoryRunsFirst")
    expect((await request("stop", run_id)).state).toBe("stopping")
    await until(run_id, "stopped")
    await request("resume", run_id)
    await f.restart("SIGKILL")
    expect((await request("status", run_id)).state).toBe("stopped")
    await f.snapshot("session.create")
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    writeFileSync(join(f.ws, "ready"), "")
    writeFileSync(join(path, "machine.toml"), header.replace("version = 1", "version = 2") + body)
    await request("resume", run_id)
    expect((await until(run_id, "failed")).reason).toContain("changed since checkpoint")
    writeFileSync(join(path, "machine.toml"), header + body)
    await request("resume", run_id)
    await until(run_id, "done")
  })
}, 40000)
