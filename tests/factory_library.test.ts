import { afterAll, expect, test } from "bun:test"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"

const dir = mkdtempSync("/tmp/pylon-machine-")
const home = join(dir, "home")
const ws = join(dir, "project")
const socket = join(dir, "daemon.sock")
mkdirSync(home)
mkdirSync(ws)
const env = { ...process.env, HOME: dir, PYLON_HOME: home, PYLON_SOCK: socket, PYLON_MACHINES_DIR: "" }

async function cli(...args: string[]) {
  const child = Bun.spawn([cliBinary, "--cwd", ws, "factory", ...args], {
    cwd: dir, env, stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 25000,
  })
  const [code, out, err] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()])
  return { code, out, err }
}

afterAll(async () => {
  if (existsSync(socket + ".pid")) {
    process.kill(Number(readFileSync(socket + ".pid", "utf8")), "SIGTERM")
    for (let i = 0; i < 120 && existsSync(socket + ".pid"); i++) await Bun.sleep(25)
  }
  rmSync(dir, { recursive: true, force: true })
})

test("offline library exports and imports original bytes, converts, reloads and never replaces a machine", async () => {
  const listing = JSON.parse((await cli("list", "--json")).out)
  expect(listing.machines.map((row: { name: string }) => row.name)).toEqual(["builder", "pr-manager", "review-sweep"])
  const exported = await cli("export", "review-sweep", "--out", "share/original.md", "--json")
  expect(exported.code).toBe(0)
  const content = readFileSync(JSON.parse(exported.out).path, "utf8").replace("name: review-sweep", "name: custom")
  writeFileSync(join(ws, "copy.md"), content)
  const imported = await cli("import", "copy.md", "--json")
  expect(JSON.parse(imported.out)).toMatchObject({ created: true, name: "custom" })
  const installed = join(home, "machines/custom/MACHINE.md")
  expect(readFileSync(installed, "utf8")).toBe(content)
  expect((await cli("import", "copy.md")).code).toBe(1)
  expect((await cli("export", "builder", "--out", "copy.md")).code).toBe(1)
  expect(readFileSync(join(ws, "copy.md"), "utf8")).toBe(content)
  const converted = await cli("convert", "custom", "--out", "new dir", "--json")
  expect(JSON.parse(converted.out).files).toContain("prompts/review.md")
  expect((await cli("convert", "custom", "--out", "new dir")).code).toBe(1)
  const plan = JSON.parse((await cli("validate", "./new dir", "--json")).out)
  expect(plan.dependencies.report).toEqual(["files", "review"])
  expect(plan.foreach.review).toEqual({ over: "files", max: 256 })
  const guarded = await cli("convert", "pr-manager", "--out", "guarded")
  expect(guarded.code).toBe(1)
  expect(guarded.err).toContain("guarded transition")
  expect(existsSync(join(ws, "guarded"))).toBe(false)
  expect(existsSync(socket)).toBe(false)
}, 30000)

test("native compiler binds --param and @file offline, emits transitions and typed contracts", async () => {
  const folder = join(ws, "typed")
  mkdirSync(folder)
  writeFileSync(join(ws, "input.md"), "Fix 42.\r\n")
  writeFileSync(join(folder, "go.md"), "Do {{task}} in {{mode}} mode.")
  writeFileSync(join(folder, "machine.toml"), `format = 1
name = "typed"
version = 1
description = "Typed values"
[run]
budget = "1m5s"
[params]
task = {type="text"}
count = {type="int"}
mode = {type="enum(fast, slow)"}
[states.go]
entry = true
agent = {prompt="go.md"}
outputs = {lines="list[int]"}
`)
  const compiled = await cli("compile", "./typed", "--param", "task=@input.md", "--param", "count=42", "--param", "mode=fast")
  expect(compiled.code).toBe(0)
  const spec = JSON.parse(compiled.out)
  expect(spec).toMatchObject({ params: { task: "Fix 42.\r\n", count: 42, mode: "fast" }, run: { budget_ms: 65000 }, transitions: [] })
  expect(spec.states[0].subagent.prompt).toContain("Do {task} in {mode} mode.")
  expect(spec.states[0].emit.outputs).toEqual([{ name: "lines", type: "list[int]" }])
  expect((await cli("compile", "./typed", "--param", "count=1", "--param", "count=2")).err).toContain("given twice")
  expect(existsSync(socket)).toBe(false)
}, 30000)

test("run a bundled MACHINE.md through daemon children, JSON capture, foreach and a text join", async () => {
  const seen: string[] = []
  const mock = Bun.serve({
    port: 0, hostname: "127.0.0.1",
    async fetch(req) {
      const { input } = await req.json() as { input: {content: string}[] }
      const prompt = input.at(-1)!.content
      seen.push(prompt)
      const delta = prompt.startsWith("Inspect the current working tree") ? '```json\n{"outline":["red","blue"]}\n```'
        : prompt.startsWith("Draft one section") ? (prompt.endsWith("red") ? "RED" : "BLUE") : "Final report"
      const events = [{ type: "response.output_text.delta", delta },
        { type: "response.completed", response: { usage: { input_tokens: 2, output_tokens: 3 } } }]
      return new Response(events.map(ev => "data: " + JSON.stringify(ev) + "\n\n").join(""), { headers: { "Content-Type": "text/event-stream" } })
    },
  })
  try {
    writeFileSync(join(home, "config.json"), JSON.stringify({ model: "local", api_key: "local", base_url: mock.url.origin + "/v1" }))
    const run = await cli("run", "builder", "--json")
    expect(run.code, run.err).toBe(0)
    expect(JSON.parse(run.out)).toMatchObject({
      name: "builder", status: "done", children: 4,
      states: { notes: { outputs: { section: "RED\n\nBLUE" } }, collect: { outputs: { merged: "Final report" } } },
    })
    expect(seen.at(-1)).toContain("RED\n\nBLUE")
  } finally {
    mock.stop(true)
  }
}, 30000)
