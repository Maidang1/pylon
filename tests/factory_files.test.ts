import { afterAll, beforeAll, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"

const root = realpathSync(mkdtempSync("/tmp/pylon-files-"))
const home = join(root, "home")
const ws = join(root, "project")
const socket = join(root, "daemon.sock")
const source = join(ws, "data", "report.bin")
const original = Buffer.from([0, 255, 42, 13, 10])
const seen: string[] = []
let mock: ReturnType<typeof Bun.serve>

async function cli(...args: string[]) {
  return runCli(0, ...args)
}

async function runCli(expectedCode: number, ...args: string[]) {
  const proc = Bun.spawn([cliBinary, "factory", ...args, "--json"], {
    cwd: ws, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 20000,
    env: { PATH: process.env.PATH, HOME: root, TMPDIR: root, PYLON_HOME: home, PYLON_SOCK: socket },
  })
  const [code, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
  if (code !== expectedCode) throw Error(err + out + JSON.stringify(seen))
  return JSON.parse(out)
}

beforeAll(() => {
  mkdirSync(home)
  mkdirSync(join(ws, "data"), { recursive: true })
  mock = Bun.serve({
    port: 0, hostname: "127.0.0.1",
    async fetch(req) {
      const { input } = await req.json() as { input: { content?: string; output?: string }[] }
      const last = input.at(-1)!
      seen.push(String(last.content ?? last.output))
      let code: string | undefined
      if (last.content?.startsWith("Check contract.")) {
        code = `try:
    await rlm.factory.emit(payload=None, count=False)
except ValueError as exc:
    assert "outputs.payload: null" in str(exc) and "outputs.count: expected int" in str(exc)
else:
    raise AssertionError("invalid batch accepted")
await rlm.factory.emit(payload={"detail": None})`
      } else if (last.content?.includes("emit(count=...)")) {
        code = "await rlm.factory.emit(count=0)"
      } else if (last.content?.startsWith("Publish.")) {
        code = `import os
from pathlib import Path
os.chdir('data')
assert (await rlm.factory.emit(report=Path("report.bin")))["missing"] == ["total"]
assert (await rlm.factory.emit(total=5))["missing"] == []
print("published")`
      } else if (last.content?.startsWith("Consume.")) {
        code = `from pathlib import Path
values = await rlm.factory.inputs()
await rlm.factory.emit(hexdata=Path(values["path"]).read_bytes().hex())`
      } else if (last.output && input.some(i => i.content?.startsWith("Publish."))) {
        // Change the original before the first child settles.
        writeFileSync(source, "changed")
      }
      const events: unknown[] = []
      if (code) {
        const item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "python_repl", arguments: "" }
        events.push({ type: "response.output_item.added", item },
          { type: "response.output_item.done", item: { ...item, arguments: JSON.stringify({ code }) } })
      } else events.push({ type: "response.output_text.delta", delta: last.content === "Legacy JSON." ? '{"value":null}' : "ready" })
      events.push({ type: "response.completed", response: { usage: { input_tokens: 2, output_tokens: 3 } } })
      return new Response(events.map(ev => "data: " + JSON.stringify(ev) + "\n\n").join(""),
        { headers: { "Content-Type": "text/event-stream" } })
    },
  })
  writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "test", model: "local", base_url: mock.url.origin + "/v1" }))
})

afterAll(async () => {
  if (existsSync(socket + ".pid")) {
    process.kill(Number(readFileSync(socket + ".pid", "utf8")), "SIGTERM")
    for (let i = 0; i < 120 && existsSync(socket + ".pid"); i++) await Bun.sleep(25)
  }
  mock?.stop(true)
  rmSync(root, { recursive: true, force: true })
})

function machine(name: string, body: string) {
  const dir = join(ws, name)
  mkdirSync(dir)
  writeFileSync(join(dir, "machine.toml"), `format=1
name="${name}"
description="Local fixture"
version=1
${body}`)
  return dir
}

test("file emit copies binary data into host session storage before downstream admission", async () => {
  writeFileSync(source, original)
  const dir = machine("binary", `[states.publish]
entry=true
agent={prompt="publish.md"}
outputs={report="file",total="int"}
next="consume"
[states.consume]
agent={prompt="consume.md"}
inputs={path="publish.report"}
outputs={hexdata="text"}
`)
  writeFileSync(join(dir, "publish.md"), "Publish.")
  writeFileSync(join(dir, "consume.md"), "Consume.")
  const { states } = await cli("run", dir)
  const path = states.publish.outputs.report
  expect(path.startsWith(join(home, "session-artifacts", states.publish.session_id, "factory-files/report/"))).toBe(true)
  expect(readFileSync(path)).toEqual(original)
  expect(readFileSync(source, "utf8")).toBe("changed")
  expect(states.publish.outputs.total).toBe(5)
  expect(states.consume.outputs.hexdata).toBe(original.toString("hex"))
}, 30000)

test("typed output repair reuses a single child and preserves previously accepted ports", async () => {
  const dir = machine("repair", `[states.check]
entry=true
agent={prompt="check.md"}
outputs={payload="json",count="int"}
retries=2
`)
  writeFileSync(join(dir, "check.md"), "Check contract.")
  const report = await cli("run", dir)
  expect(report.children).toBe(1)
  expect(report.states.check).toMatchObject({ attempt: 1, prompted: true, outputs: { payload: { detail: null }, count: 0 } })
}, 30000)

test("a child still owing an output after repair does not spawn another writer", async () => {
  const dir = machine("owed", `[states.check]
entry=true
agent={prompt="check.md"}
outputs={artifact="text"}
retries=2
`)
  writeFileSync(join(dir, "check.md"), "Omit the artifact.")
  const report = await runCli(1, "run", dir)
  expect(report.reason).toContain("missing_output")
  expect(report.children).toBe(1)
  expect(report.states.check).toMatchObject({ attempt: 1, prompted: true, status: "failed" })
}, 30000)

test("v1 joins fire independently and a legacy named JSON null is a captured value", async () => {
  const file = join(ws, "groups.md")
  const groups = [["a", "b"], ["b", "c"]]
  const spec = {
    states: [
      { id: "a", entry: true, subagent: { prompt: "Legacy JSON." }, outputs: [{ name: "value", type: "json" }] },
      ...["b", "c"].map(id => ({ id, entry: true, subagent: { prompt: id } })),
      { id: "end", max_entries: 2, subagent: { prompt: "Joined." } },
    ],
    transitions: groups.map(from => ({ from, to: "end" })),
  }
  writeFileSync(file, ["---", "name: groups", "description: Independent joins", "---",
    "```machine-spec", JSON.stringify(spec), "```", ""].join("\n"))
  expect((await cli("validate", file)).join_groups.end).toEqual(groups)
  const report = await cli("run", file)
  expect(report.states.a.outputs).toEqual({ value: null })
  expect(report.states.end.entries_used).toBe(2)
  expect(report.children).toBe(5)
  expect(report.transitions).toBe(2)
}, 30000)

test("managed resident keeps its driver until stop and can be admitted again on resume", async () => {
  const dir = machine("watch", `[states.watch]
entry=true
resident=true
agent={prompt="watch.md"}
`)
  writeFileSync(join(dir, "watch.md"), "Resident fixture.")
  const started = await cli("start", dir)
  async function until(resident: boolean, previous?: string) {
    for (let i = 0; i < 100; i++) {
      const row = await cli("status", started.run_id)
      const watch = row.report?.states?.watch
      if (resident ? watch?.status === "resident" && watch.session_id !== previous && row.state === "running" : row.state === "stopped") return row
      if (row.state === "failed" || row.state === "done") throw Error(JSON.stringify(row))
      await Bun.sleep(40)
    }
    throw Error("Timed out waiting for a resident status change")
  }
  const first = await until(true)
  expect(first.report.states.watch.id).toMatch(/^rlm-/)
  for (let i = 0; i < 80 && !seen.includes("Resident fixture."); i++) await Bun.sleep(40)
  expect(seen).toContain("Resident fixture.")
  await cli("stop", started.run_id)
  await until(false)
  await cli("resume", started.run_id)
  const second = await until(true, first.report.states.watch.session_id)
  expect(second.report.states.watch.session_id).not.toBe(first.report.states.watch.session_id)
  expect(second.report.states.watch.attempts[0].id).toBe(first.report.states.watch.id)
  await cli("stop", started.run_id)
  await until(false)
}, 35000)
