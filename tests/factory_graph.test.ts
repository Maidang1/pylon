import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("Factory validates Python offline and runs a typed feedback loop, retry and selected agent in the daemon", async () => {
  await withSessionDaemon(async f => {
    const machine = join(f.ws, ".pylon/machines/iterate")
    mkdirSync(machine, { recursive: true })
    writeFileSync(join(machine, "machine.toml"), `format = 1
name = "iterate"
version = 1
description = "Exercise typed routes and retries"
[types.decision]
again = "bool"
count = "int"
[states.choose]
entry = true
kind = "python"
run = "step.py:choose"
max_entries = 3
retries = 1
inputs = { before = "choose.result?" }
outputs = { result = "decision" }
route = { on = "result.again", true = "choose", false = "report" }
[states.report]
agent = { prompt = "agent.md" }
inputs = { decision = "choose.result" }
`)
    writeFileSync(join(machine, "agent.md"), "Review {{decision}}")
    writeFileSync(join(machine, "step.py"), `from pathlib import Path
log = Path("executed")
async def choose(inputs):
    print("this output must not corrupt the result")
    n = (inputs["before"] or {}).get("count", 0) + 1
    with log.open("a") as f:
        f.write(str(n))
    if log.read_text() == "1":
        raise ValueError("retry once")
    return {"result": {"again": n < 2, "count": n}}
`)
    const check = Bun.spawn([cliBinary, "factory", "validate", "iterate", "--json"], {
      cwd: f.ws, env: { ...process.env, PYLON_HOME: f.home }, stdout: "pipe", stderr: "pipe",
    })
    const [code, out, err] = await Promise.all([check.exited, new Response(check.stdout).text(), new Response(check.stderr).text()])
    expect(code, err).toBe(0)
    expect(JSON.parse(out)).toMatchObject({ routes: { choose: { on: "result.again" } }, python: { choose: "step.py:choose" } })
    expect(existsSync(join(f.ws, "executed"))).toBe(false)

    await f.snapshot("session.create")
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    const [, end] = await Promise.all([f.waitForIdle(), f.request("prompt.submit", {
      text: '!import json\nprint(json.dumps(await rlm.factory.run("iterate")))',
    }, "ptc.exec_end")])
    expect(end.payload.error || end.payload.ok).toBe(true)
    const report = JSON.parse(end.payload.stdout)
    expect(report).toMatchObject({ status: "done", children: 1, transitions: 2, states: {
      choose: { entries_used: 2, outputs: { result: { again: false, count: 2 } } }, report: { status: "done" },
    } })
    expect(report.states.choose.history[0].attempts[0].error).toContain("retry once")
    expect(report.states.report.result).toContain("answer: Review")
    expect(readFileSync(join(f.ws, "executed"), "utf8")).toBe("112")
    expect(f.modelInputs).toHaveLength(1)
  })
}, 35000)
