import { cliBinary } from "./helpers/cli"
import { afterAll, beforeAll, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"

const command = [cliBinary]
const root = mkdtempSync("/tmp/pylon-factory-cli-")
const workspace = join(root, "project")
const home = join(root, "home")
const machine = join(workspace, "quoted ' machine")
const socket = join(root, "daemon.sock")
const marker = join(workspace, "project-python-executed")
const env = { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: socket, PYTHONPATH: workspace,
  PYLON_MACHINES_DIR: join(root, "empty-bundle") }
let mock: ReturnType<typeof Bun.serve>

async function cli(args: string[]) {
  const proc = Bun.spawn([...command, ...args], { cwd: workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 20000 })
  const [code, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
  return { code, out, err }
}

const manifest = `format = 1
name = "report"
version = 1
description = "Read a topic."
[params]
topic = { type = "text" }
[states.first]
entry = true
agent = { prompt = "prompt.md" }
`

function libraryMachine(base: string, name: string, prompt: string) {
  const dir = join(base, "machines", name)
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, "machine.toml"), manifest.replace('name = "report"', `name = "${name}"`))
  writeFileSync(join(dir, "prompt.md"), prompt)
  return dir
}

beforeAll(() => {
  mkdirSync(machine, { recursive: true })
  mkdirSync(home)
  writeFileSync(join(machine, "machine.toml"), manifest)
  writeFileSync(join(machine, "prompt.md"), "Topic {{topic}}")
  const projectCode = `open(${JSON.stringify(marker)}, "w").close()`
  writeFileSync(join(workspace, "sitecustomize.py"), projectCode)
  writeFileSync(join(machine, "project.py"), projectCode)
  mock = Bun.serve({
    port: 0, hostname: "127.0.0.1",
    async fetch(req) {
      const { input } = await req.json() as { input: {content?: string; type?: string; output?: string}[] }
      const last = input.at(-1)!
      const events: unknown[] = []
      let code: string | undefined
      if (last.content === "Topic write") code = 'fs.write("reviewed.txt", "allowed")'
      if (last.content?.startsWith("Produce numbers\n")) code = "await rlm.factory.emit(numbers=[7, 3, 9, 4])"
      if (last.content?.startsWith("Double ")) {
        code = 'n = (await rlm.factory.inputs())["n"]\nawait rlm.factory.emit(value=n*2, line=str(n))'
      }
      if (code) {
        const item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "python_repl", arguments: "" }
        events.push({ type: "response.output_item.added", item },
          { type: "response.output_item.done", item: { ...item, arguments: JSON.stringify({ code }) } })
      } else {
        events.push({ type: "response.output_text.delta", delta: String(last.output ?? last.content) })
      }
      events.push({ type: "response.completed", response: { usage: { input_tokens: 2, output_tokens: 3 } } })
      return new Response(events.map(ev => "data: " + JSON.stringify(ev) + "\n\n").join(""), { headers: { "Content-Type": "text/event-stream" } })
    },
  })
  writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "test", base_url: mock.url.origin + "/v1", model: "local" }))
})

afterAll(async () => {
  if (existsSync(socket + ".pid")) {
    process.kill(Number(readFileSync(socket + ".pid", "utf8")), "SIGTERM")
    for (let i = 0; i < 100 && existsSync(socket + ".pid"); i++) await Bun.sleep(25)
  }
  mock?.stop(true)
  rmSync(root, { recursive: true, force: true })
})

test("factory validate works offline, checks bindings and rejects project Python states", async () => {
  const result = await cli(["factory", "validate", machine, "--json"])
  expect(result.code).toBe(0)
  expect(JSON.parse(result.out)).toMatchObject({ name: "report", required_params: ["topic"], dependencies: { first: [] } })
  const missing = await cli(["factory", "validate", join(machine, "machine.toml"), "--params", "{}"])
  expect(missing.code).toBe(1)
  expect(missing.err).toContain("params.topic")
  const unsupported = join(workspace, "unsupported")
  mkdirSync(unsupported)
  writeFileSync(join(unsupported, "machine.toml"), manifest.replace('agent = { prompt = "prompt.md" }', 'kind = "python"\nrun = "project.py:run"'))
  writeFileSync(join(unsupported, "project.py"), readFileSync(join(machine, "project.py")))
  const denied = await cli(["factory", "validate", unsupported])
  expect(denied.code).toBe(1)
  expect(denied.err).toContain("states.first.kind")
  expect(existsSync(socket)).toBe(false)
  expect(existsSync(marker)).toBe(false)
}, 30000)

test("factory list and named validation share the offline project and user library", async () => {
  const project = join(workspace, ".pylon")
  const selected = libraryMachine(project, "review", "Project {{topic}}")
  libraryMachine(home, "review", "Personal {{topic}}")
  libraryMachine(home, "audit", "Audit {{topic}}")
  libraryMachine(home, "broken", "Shadowed {{topic}}")
  const broken = libraryMachine(project, "broken", "Ignored")
  writeFileSync(join(broken, "machine.toml"), manifest.replace('name = "report"', 'name = "broken"')
    .replace('agent = { prompt = "prompt.md" }', 'kind = "python"\nrun = "project.py:run"'))
  writeFileSync(join(broken, "project.py"), readFileSync(join(machine, "project.py")))
  const result = await cli(["factory", "list", "--json"])
  expect(result.code).toBe(0)
  const library = JSON.parse(result.out)
  expect(library.ok).toBe(true)
  expect(library.machines).toHaveLength(2)
  expect(library.machines[0]).toMatchObject({ source: "user", name: "audit" })
  expect(library.machines[1]).toMatchObject({
    name: "review", source: "project", description: "Read a topic.", required_params: ["topic"],
  })
  expect(realpathSync(library.machines[1].path)).toBe(realpathSync(selected))
  expect(library.warnings).toHaveLength(1)
  expect(library.warnings[0]).toContain("states.first.kind")
  const text = await cli(["factory", "list"])
  expect(text.out).toContain("review  project  Read a topic.")
  expect(text.err).toContain("states.first.kind")
  const valid = await cli(["factory", "validate", "audit", "--json"])
  expect(valid.code).toBe(0)
  expect(JSON.parse(valid.out)).toMatchObject({ name: "audit", required_params: ["topic"] })
  const blocked = await cli(["factory", "validate", "broken"])
  expect(blocked.code).toBe(1)
  expect(blocked.err).toContain("exists but is broken")
  expect(blocked.err).toContain("states.first.kind")
  const other = await cli(["--cwd", machine, "factory", "list", "--json"])
  expect(JSON.parse(other.out).machines.map((item: { source: string }) => item.source)).toEqual(["user", "user", "user"])
  expect(existsSync(socket)).toBe(false)
  expect(existsSync(marker)).toBe(false)
}, 30000)

test("factory run by name passes bindings to the selected local machine", async () => {
  libraryMachine(home, "inspect", "Personal {{topic}}")
  libraryMachine(join(workspace, ".pylon"), "inspect", "Project {{topic}}")
  const result = await cli(["factory", "run", "inspect", "--params", '{"topic":"docs"}', "--json"])
  expect(result.code).toBe(0)
  expect(JSON.parse(result.out)).toMatchObject({
    name: "inspect", status: "done", children: 1, states: { first: { result: "Project docs" } },
  })
  expect(existsSync(marker)).toBe(false)
}, 30000)

test("factory run treats quoted arguments as data, returns child handles and a nonzero budget exit", async () => {
  const topic = `it's "literal"\n__import__('nothing') ${"x".repeat(18_000)}`
  const result = await cli(["factory", "run", machine, "--params", JSON.stringify({ topic }), "--json"])
  expect(result.code).toBe(0)
  const report = JSON.parse(result.out)
  expect(report).toMatchObject({ status: "done", states: { first: { result: "Topic " + topic } } })
  expect(report.states.first.id).toMatch(/^rlm-/)
  expect(result.err).toContain(report.session_id)
  expect(existsSync(marker)).toBe(false)
  const capped = join(workspace, "capped")
  mkdirSync(capped)
  writeFileSync(join(capped, "machine.toml"), manifest.replace("[states.first]", "[run]\nmax_children = 1\n[states.first]") +
    'next = "more"\n[states.more]\nagent = { prompt = "prompt.md" }\n')
  writeFileSync(join(capped, "prompt.md"), "Hello")
  const limited = await cli(["factory", "run", capped, "--params", '{"topic":"t"}', "--json"])
  expect(limited.code).toBe(1)
  expect(JSON.parse(limited.out)).toMatchObject({ status: "budget_exceeded", reason: "run.max_children",
    states: { first: { status: "done" }, more: { status: "pending" } } })
}, 30000)

test("factory run rejects a project Python node before starting it", async () => {
  const dir = join(workspace, "python-node")
  mkdirSync(dir)
  writeFileSync(join(dir, "machine.toml"), manifest.replace('agent = { prompt = "prompt.md" }', 'kind = "python"\nrun = "project.py:run"'))
  writeFileSync(join(dir, "project.py"), readFileSync(join(machine, "project.py")))
  const result = await cli(["factory", "run", dir, "--params", '{"topic":"attempt"}'])
  expect(result.code).toBe(1)
  expect(result.err).toContain("states.first.kind")
  expect(existsSync(marker)).toBe(false)
}, 30000)

test("factory foreach runs capped children and passes ordered typed outputs to one successor", async () => {
  const dir = join(workspace, "foreach")
  mkdirSync(dir)
  writeFileSync(join(dir, "machine.toml"), `format = 1
name = "numbers"
version = 1
description = "Double the first three values."
[run]
max_parallel = 2
max_children = 5
max_transitions = 2
[states.source]
entry = true
agent = { prompt = "source.md" }
outputs = { numbers = "list[int]" }
next = "double"
[states.double]
agent = { prompt = "double.md" }
inputs = { n = "source.numbers" }
foreach = { over = "n", max = 3 }
outputs = { value = "int", line = "text" }
next = "report"
[states.report]
agent = { prompt = "report.md" }
inputs = { results = "double.value", lines = "double.line" }
`)
  writeFileSync(join(dir, "source.md"), "Produce numbers")
  writeFileSync(join(dir, "double.md"), "Double {{n}}")
  writeFileSync(join(dir, "report.md"), "Results {{results}} from {{lines}}")
  const plan = await cli(["factory", "validate", dir, "--json"])
  expect(plan.code).toBe(0)
  expect(JSON.parse(plan.out).foreach).toEqual({ double: { over: "n", max: 3 } })
  const result = await cli(["factory", "run", dir, "--json"])
  expect(result.code).toBe(0)
  const report = JSON.parse(result.out)
  expect(report).toMatchObject({ status: "done", children: 5, transitions: 2 })
  expect(report.states.double).toMatchObject({
    status: "done", foreach: { total: 4, truncated: 1 },
    outputs: { value: [14, 6, 18], line: "7\n\n3\n\n9" },
  })
  const instances = report.states.double.instances
  expect(instances).toHaveLength(3)
  expect(new Set(instances.map((item: { id: string }) => item.id)).size).toBe(3)
  for (const instance of instances) {
    expect(instance.id).toMatch(/^rlm-/)
    expect(instance.session_id).toBeTruthy()
    expect(instance.status).toBe("done")
  }
  expect(report.states.report.result).toBe("Results [14, 6, 18] from 7\n\n3\n\n9")
  expect((await cli(["factory", "validate", dir])).out).toContain("foreach n · max 3")
  const plain = await cli(["factory", "run", dir])
  expect(plain.code).toBe(0)
  expect(plain.out).toContain("selected 3/4 · 1 skipped by foreach.max")
  expect(plain.out).toMatch(/\[2\] rlm-\d+  done/)
}, 30000)

test("factory run leaves a noninteractive child write subject to approval", async () => {
  const result = await cli(["factory", "run", machine, "--params", '{"topic":"write"}', "--json"])
  expect(result.err).toContain("Rejected approval request")
  expect(JSON.parse(result.out).states.first.result).toContain("Rejected")
  expect(existsSync(join(workspace, "reviewed.txt"))).toBe(false)
}, 30000)

test("factory run in a terminal asks before the child write and accepts a single approval", async () => {
  let output = ""
  let approved = false
  const proc = Bun.spawn([...command, "factory", "run", machine, "--params", '{"topic":"write"}'], {
    cwd: workspace, env, timeout: 15000,
    terminal: {
      data(term, bytes) {
        output += Buffer.from(bytes).toString()
        if (!approved && output.includes("Allow this action once?")) {
          approved = true
          term.write("y\n")
        }
      },
    },
  })
  try {
    expect(await proc.exited).toBe(0)
    expect(approved).toBe(true)
    expect(output).toContain("reviewed.txt")
    expect(readFileSync(join(workspace, "reviewed.txt"), "utf8")).toBe("allowed")
  } finally { proc.terminal?.close() }
}, 20000)
