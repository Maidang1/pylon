import { afterAll, beforeAll, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"

const command = process.env.PYLON_CLI_BINARY ? [process.env.PYLON_CLI_BINARY]
  : [process.execPath, resolve(import.meta.dir, "../src/index.tsx")]
const root = mkdtempSync("/tmp/pylon-factory-cli-")
const workspace = join(root, "project")
const home = join(root, "home")
const machine = join(workspace, "quoted ' machine")
const socket = join(root, "daemon.sock")
const marker = join(workspace, "project-python-executed")
const env = { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: socket, PYTHONPATH: workspace }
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
      if (last.content === "Topic write") {
        const item = { type: "function_call", id: "fc_1", call_id: "call_1", name: "python_repl", arguments: "" }
        events.push({ type: "response.output_item.added", item },
          { type: "response.output_item.done", item: { ...item, arguments: JSON.stringify({ code: 'fs.write("reviewed.txt", "allowed")' }) } })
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
