import { expect, test } from "bun:test"
import { existsSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("SDK forwards structured delegation and keeps legacy spawn arguments unchanged", () => {
  const result = Bun.spawnSync(["python3.12", "-B", "-c", `
import asyncio
from ptc_worker.sdk.rlm import RlmSDK

class Rpc:
    async def host_call_async(self, method, args):
        return method, args

async def check():
    sdk = RlmSDK(Rpc())
    legacy = {"task": "inspect", "name": None, "background": True}
    assert await sdk.spawn("inspect") == ("rlm.spawn", legacy)
    opts = dict(contract="API v1", constraints=["no deps"], owned_paths=[],
                success_criteria=["tests pass"], verify="exit 7")
    assert await sdk.spawn("inspect", **opts) == ("rlm.spawn", {**legacy, **opts})
    tasks = ["inspect", dict(task="test", **opts)]
    assert await sdk.gather(tasks) == ("rlm.gather", {"tasks": tasks})
asyncio.run(check())
`], { cwd: join(import.meta.dir, "../python") })
  expect(result.stderr.toString()).toBe("")
  expect(result.exitCode).toBe(0)
})

test("overlap queues through verification, disjoint scopes proceed, and follow-ups refresh evidence", async () => {
  await withSessionDaemon(async ({ snapshot, request, modelInputs }) => {
    await snapshot("session.create", { session_id: "coordination" })
    await request("mode.set", { mode: "full_access" }, "mode.changed")
    // Hold the first scope until the parent observes the other two tasks.
    const text = `!import json
cmd = "i=0; while [ ! -e release ] && [ $i -lt 100 ]; do sleep .05; i=$((i+1)); done; test -f release && echo observed"
first = await rlm.spawn("first", owned_paths=["src/"], verify=cmd)
second = await rlm.spawn("I passed", owned_paths=["src/a"], verify="test -e fixed || { echo missing >&2; exit 7; }")
free = await rlm.spawn("unrelated", owned_paths=["src2"], background=False)
snapshot = await rlm.collect([first["id"], second["id"]])
fs.write("release", "yes")
done = await rlm.collect([first["id"], second["id"]], timeout_ms=10000)
failed = await rlm.wait(second["id"])
fs.write("fixed", "yes")
await rlm.send(second["id"], "check again")
fixed = await rlm.wait(second["id"])
print(json.dumps([snapshot, free, done, failed, fixed]))`
    const end = await request("prompt.submit", { text }, "ptc.exec_end")
    expect(end.payload.error || end.payload.ok).toBe(true)
    const [pending, free, done, failed, fixed] = JSON.parse(String(end.payload.stdout))
    expect(pending[0].verification.passed).toBeNull()
    expect(pending[1]).toMatchObject({ status: "queued", owned_paths: ["src/a"] })
    expect(free).toMatchObject({ status: "done", ok: true })
    expect(free).not.toHaveProperty("verification")
    expect(done[0]).toMatchObject({ accepted: true, ok: true, verification: { passed: true, exit_code: 0, stdout: "observed\n" } })
    expect(done[1]).toEqual(failed)
    expect(failed).toMatchObject({ status: "done", ok: false, accepted: false, result: "answer: I passed",
      verification: { passed: false, exit_code: 7, stderr: "missing\n" } })
    expect(fixed).toMatchObject({ id: failed.id, ok: true, accepted: true, verification: { passed: true, exit_code: 0 } })
    expect(modelInputs).toHaveLength(4)
  })
}, 20_000)

test("gather provides a persistent contract and enforces scoped SDK writes, including symlink targets", async () => {
  const code = `edit.create("src/a", "start")
edit.replace("src/a", "start", "ready")
fs.write("src/b", "ok")
for write in [lambda: fs.write("src2/b", "no"), lambda: edit.create("src/../bad", "no"),
              lambda: edit.replace("protected", "original", "no"), lambda: fs.write("src/link/x", "no")]:
    try:
        write()
    except Exception as err:
        print(str(err))`
  const prompts: string[] = []
  const model = Bun.serve({
    port: 0,
    async fetch(req) {
      const { instructions, input } = await req.json() as { instructions: string; input: Array<{ type?: string; output?: string }> }
      prompts.push(instructions)
      const last = input.at(-1)
      const item = { type: "function_call", id: "fc1", call_id: "call1", name: "python_repl", arguments: JSON.stringify({ code }) }
      const events = [
        last?.type === "function_call_output"
          ? { type: "response.output_text.delta", delta: last.output }
          : { type: "response.output_item.done", item },
        { type: "response.completed", response: { usage: { input_tokens: 10, output_tokens: 10 } } },
      ]
      return new Response(events.map(e => `data: ${JSON.stringify(e)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } })
    },
  })
  try {
    await withSessionDaemon(async ({ home, ws, restart, snapshot, request }) => {
      const path = join(home, "config.json")
      const cfg = JSON.parse(readFileSync(path, "utf8"))
      writeFileSync(path, JSON.stringify({ ...cfg, base_url: `http://127.0.0.1:${model.port}/v1` }))
      mkdirSync(join(ws, "src"))
      mkdirSync(join(ws, "src2"))
      symlinkSync("../src2", join(ws, "src/link"))
      writeFileSync(join(ws, "protected"), "original")
      await restart()
      await snapshot("session.create", { session_id: "scope" })
      await request("mode.set", { mode: "full_access" }, "mode.changed")
      const task = { task: "implement", contract: "preserve widget API", constraints: ["avoid dependencies"],
        success_criteria: ["widget is ready"], owned_paths: ["src"], verify: "grep -qx ready src/a && grep -qx ok src/b" }
      const text = `!import json\nprint(json.dumps(await rlm.gather([${JSON.stringify(task)}])))`
      const end = await request("prompt.submit", { text }, "ptc.exec_end")
      expect(end.payload.error || end.payload.ok).toBe(true)
      const [row] = JSON.parse(String(end.payload.stdout))
      expect(row).toMatchObject({ ok: true, verification: { passed: true }, owned_paths: ["src"] })
      expect(row.result.match(/Outside delegated owned_paths/g)).toHaveLength(4)
      expect(readFileSync(join(ws, "protected"), "utf8")).toBe("original")
      for (const rel of ["src2/b", "src2/x", "bad"]) expect(existsSync(join(ws, rel))).toBe(false)
      expect(prompts).toHaveLength(2)
      for (const prompt of prompts) {
        for (const detail of [task.contract, ...task.constraints, ...task.success_criteria, '"owned_paths":["src"]']) expect(prompt).toContain(detail)
      }
    })
  } finally {
    model.stop(true)
  }
}, 20_000)
