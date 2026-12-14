import { afterAll, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"

const root = mkdtempSync("/tmp/pylon-factory-compile-")
const ws = join(root, "workspace")
const home = join(root, "home")
const socket = join(root, "daemon.sock")
mkdirSync(ws)
mkdirSync(home)

async function cli(...args: string[]) {
  const child = Bun.spawn([cliBinary, "--cwd", ws, "factory", ...args], {
    cwd: root,
    env: { PATH: process.env.PATH, HOME: home, TMPDIR: root, PYLON_HOME: home, PYLON_SOCK: socket },
    stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 15000,
  })
  const [code, out, err] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()])
  return { code, out, err }
}

afterAll(() => rmSync(root, { recursive: true, force: true }))

test("offline compile resolves roles, rubric and file params without importing a Python node", async () => {
  const dir = join(ws, "review")
  mkdirSync(dir)
  writeFileSync(join(ws, "task.txt"), "修复 = 1\r\n")
  writeFileSync(join(dir, "check.md"), "Check {{ task }}")
  writeFileSync(join(dir, "rules.toml"), '[[rule]]\nid="docs.bound"\ncheck="Consider {{limit}}."\ndefault="major"')
  writeFileSync(join(dir, "done.py"), 'raise AssertionError("must never run")\ndef finish(inputs): pass\n')
  writeFileSync(join(dir, "machine.toml"), `format = 1
name = "review"
version = 2
description = "Review task"
[params]
task = { type = "text" }
limit = { type = "int" }
path = { type = "file" }
[roles]
reviewer = { model = "fixture/reviewer", thinking = "high" }
[states.check]
entry = true
agent = { prompt = "check.md", role = "reviewer", thinking = "low", rubric = "rules.toml" }
outputs = { report = "file" }
next = "done"
[states.done]
kind = "python"
run = "done.py:finish"
inputs = { report = "check.report" }
`)
  const bad = await cli("compile", "./review", "--param", "limt=3", "--param", "limit=false")
  expect(bad.code).toBe(1)
  expect(bad.out).toBe("")
  for (const key of ["params.limt", "params.task", "params.limit", "params.path"]) expect(bad.err).toContain(key)
  const result = await cli("compile", "./review", "--param", "task=@task.txt", "--param", "limit=3", "--param", "path=123")
  expect(result.code, result.err).toBe(0)
  const spec = JSON.parse(result.out)
  expect(spec.params).toEqual({ task: "修复 = 1\r\n", limit: 3, path: "123" })
  const [check, done] = spec.states
  expect(check.subagent).toMatchObject({ model: "fixture/reviewer", thinking: "low" })
  expect(check.subagent.prompt).toContain("Check {task}\n\n## Rubric")
  expect(check.subagent.prompt).toContain("(major): Consider {limit}.\n\n## Outputs")
  expect(check.emit.outputs).toEqual([{ name: "report", type: "file" }])
  expect(done.inputs).toEqual([{ name: "report", type: "json", from: "check.report" }])
  expect(done.python).toMatchObject({ import: "done", callable: "finish" })
  expect(existsSync(socket)).toBe(false)
}, 30000)

test("convert preserves agent options, optional inputs, null guards and resident leaves across a real CLI reload", async () => {
  const source = {
    run: { budget_ms: 3661000, failure_policy: "continue" },
    states: [
      { id: "scan", entry: true, subagent: { prompt: "Scan." }, outputs: [{ name: "info", type: "text" }] },
      {
        id: "watch", lifecycle: "resident", budget_ms: 61000, failure_policy: "escalate",
        subagent: { prompt: "Use {item} and {{item}}. Keep {other}.", name: "listener", model: "fixture/local", thinking: "low" },
        inputs: [{ name: "item", type: "text", from: "scan.info", optional: true }],
      },
    ],
    transitions: [{ from: "scan", to: "watch", when: null, on: "settled" }],
  }
  const doc = ["---", "name: listener", "description: Watch", "version: 3", "---", "```machine-spec", JSON.stringify(source), "```"].join("\n")
  writeFileSync(join(ws, "source.md"), doc)
  const converted = await cli("convert", "source.md", "--out", "new dir", "--json")
  expect(converted.code, converted.err).toBe(0)
  expect(JSON.parse(converted.out)).toMatchObject({
    ok: true, name: "listener", files: ["machine.toml", "prompts/scan.md", "prompts/watch.md"],
  })
  expect(readFileSync(join(ws, "new dir/prompts/watch.md"), "utf8")).toBe("Use {{item}} and {{item}}. Keep {other}.\n")
  const toml = readFileSync(join(ws, "new dir/machine.toml"), "utf8")
  expect(toml).toContain('budget = "1h1m1s"')
  expect(toml).toContain('budget = "1m1s"')
  const compiled = await cli("compile", "./new dir")
  expect(compiled.code, compiled.err).toBe(0)
  const spec = JSON.parse(compiled.out)
  expect(spec.run).toEqual(source.run)
  expect(spec.transitions).toEqual([{ from: "scan", to: "watch" }])
  expect(spec.states[1]).toMatchObject({
    lifecycle: "resident", budget_ms: 61000, failure_policy: "escalate",
    subagent: { name: "listener", model: "fixture/local", thinking: "low" },
    inputs: source.states[1]!.inputs, emit: { outputs: [], records: {} },
  })
  expect(spec.states[1].subagent.prompt).toContain("Use {item} and {item}. Keep {other}.\n\n## Inputs")
  expect(readFileSync(join(ws, "source.md"), "utf8")).toBe(doc)
  expect(existsSync(socket)).toBe(false)
}, 30000)

test("convert reports both guarded arms as JSON without creating the destination", async () => {
  const result = await cli("convert", "pr-manager", "--out", "guarded", "--json")
  expect(result.code).toBe(1)
  expect(result.out).toBe("")
  expect(result.err).toContain('"reviewing" -> fixing')
  expect(result.err).toContain('"value":false')
  expect(result.err).toContain('"reviewing" -> monitoring')
  expect(result.err).toContain('"value":true')
  expect(existsSync(join(ws, "guarded"))).toBe(false)
  expect(existsSync(socket)).toBe(false)
}, 30000)

test("compiled emit contracts round trip through convert without duplicating instructions or overwriting files", async () => {
  const dir = join(ws, "contracts")
  mkdirSync(dir)
  writeFileSync(join(dir, "agent.md"), "Produce a review.")
  writeFileSync(join(dir, "machine.toml"), `format=1
name="contracts"
version=1
description="A contract"
[types.issue]
level="enum(nit, major)"
line="int?"
[types.review]
issues="list[issue]"
[states.review]
entry=true
agent={prompt="agent.md"}
outputs={result="review", patch="file"}
next="end"
[states.end]
agent={prompt="agent.md"}
inputs={review="review.result", patch="review.patch"}
`)
  const spec = JSON.parse((await cli("compile", dir)).out)
  function writeSpec() {
    writeFileSync(join(ws, "typed.md"), ["---", "name: contracts", "description: Test", "---",
      "```machine-spec", JSON.stringify(spec), "```"].join("\n"))
  }
  writeSpec()
  const converted = await cli("convert", "typed.md", "--out", "restored", "--json")
  expect(converted.code, converted.err).toBe(0)
  expect(JSON.parse((await cli("compile", "./restored")).out)).toEqual(spec)
  const prompt = join(ws, "restored/prompts/review.md")
  expect(readFileSync(prompt, "utf8")).toBe("Produce a review.\n")
  writeFileSync(prompt, "my changes")
  expect((await cli("convert", "typed.md", "--out", "restored")).code).toBe(1)
  expect(readFileSync(prompt, "utf8")).toBe("my changes")
  spec.states[0].emit.outputs[0].type = "text"
  writeSpec()
  const rejected = await cli("convert", "typed.md", "--out", "bad-contract")
  expect(rejected.code).toBe(1)
  expect(rejected.err).toContain("must match")
  expect(existsSync(join(ws, "bad-contract"))).toBe(false)
}, 30000)
