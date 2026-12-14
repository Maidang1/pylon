import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { existsSync, mkdirSync, readFileSync, symlinkSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
type RequestBody = { instructions: string; input: { role?: string; content?: string }[] }

async function capture(f: Fixture, run: (calls: RequestBody[]) => Promise<void>, retry?: () => void) {
  const calls: RequestBody[] = []
  const model = Bun.serve({ hostname: "127.0.0.1", port: 0, async fetch(req) {
    const body = await req.json() as RequestBody
    calls.push(body)
    if (retry && calls.length === 1) {
      retry()
      return new Response("temporary fixture", { status: 503 })
    }
    // A revived kernel can append a developer notice after the user row.
    const delta = "answer: " + body.input.findLast(row => row.role === "user")?.content
    const events = [{ type: "response.output_text.delta", delta },
      { type: "response.completed", response: { usage: { input_tokens: 1, output_tokens: 1 } } }]
    return new Response(events.map(e => "data: " + JSON.stringify(e) + "\n\n").join(""), { headers: { "content-type": "text/event-stream" } })
  } })
  try {
    await f.request("config.set", { base_url: model.url.href + "v1", api_key: "test" }, "config.snapshot")
    await run(calls)
  } finally { model.stop(true) }
}

function skill(base: string, name: string, code?: string, manual = false) {
  const dir = join(base, "skills", name)
  mkdirSync(dir, { recursive: true })
  writeFileSync(join(dir, "SKILL.md"), [
    "---", "name: " + name, "description: fixture " + name, "disable-model-invocation: " + manual, "---", "Body of " + name,
  ].join("\n"))
  if (code !== undefined) {
    const src = join(dir, "src", name.replaceAll("-", "_"))
    mkdirSync(src, { recursive: true })
    writeFileSync(join(dir, "pyproject.toml"), '[project]\nname = "' + name + '"\nversion = "1.0"\n')
    writeFileSync(join(src, "__init__.py"), code)
  }
  return dir
}

async function cell(f: Fixture, code: string) {
  const [, end] = await Promise.all([f.waitForIdle(), f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")])
  expect(end.payload.ok, String(end.payload.error)).toBe(true)
}

const notices = (f: Fixture, type: string) => f.replay.filter(e => e.type === "system.notice" && e.payload.custom_type === type)
const inspect = async (f: Fixture) => (await f.request("prompt.inspect", {}, "prompt.instructions")).payload

test("real PTY and model separate root skill problems from kernel import failures", async () => {
  await withSessionDaemon(f => capture(f, async calls => {
    const { home, ws, bin } = f
    const project = join(ws, ".pylon")
    const mark = join(ws, "loaded")
    const forbidden = join(ws, "should-not-run")
    const unsafe = 'open("should-not-run", "w").close()'
    skill(home, "working-kit", 'with open("loaded", "a") as mark: mark.write("once")\nanswer = 42')
    const broken = skill(home, "broken-kit", "import missing_pylon_dependency")
    skill(home, "hidden-kit", unsafe, true)
    skill(project, "working-kit", unsafe)
    skill(project, "workspace-kit", unsafe)
    const external = skill(project, "external-kit", unsafe)
    symlinkSync(external, join(home, "skills", "external-kit"), "dir")
    const script = skill(home, "script-only")
    writeFileSync(join(script, "run.py"), unsafe)
    const invalid = skill(project, "bad-yaml")
    writeFileSync(join(invalid, "SKILL.md"), "---\nname: invalid\n")
    const session_id = "skill-diagnostics"
    await f.snapshot("session.create", { session_id })
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    await f.request("skills.list", {}, "skills.state")
    expect((await inspect(f)).text).not.toContain("[python-skills-unavailable]")
    expect(existsSync(mark)).toBe(false)
    expect(notices(f, "skill_problems")).toHaveLength(0)
    const screen = new Terminal({ cols: 142, rows: 46, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, "resume", session_id], {
      cwd: ws,
      env: { ...process.env, PYLON_DAEMON_BIN: bin, PYLON_HOME: home, PYLON_SOCK: join(home, "../daemon.sock"),
        TERM: "xterm-256color", COLORTERM: "truecolor" },
      terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const frame = () => Array.from({ length: screen.rows }, (_, i) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
    async function shown(text: string) {
      const start = Date.now()
      while (!frame().includes(text)) {
        if (proc.exitCode != null || Date.now() - start > 7000) throw Error("Expected " + text + "\n" + frame())
        await Bun.sleep(20)
      }
    }
    try {
      await shown("mock")
      await f.prompt("first request")
      await shown("answer: first request")
      await shown("Some skills did not load")
      await shown("Python skills unavailable · broken-kit")
      await shown("missing_pylon_dependency")
      await f.prompt("second request")
      await shown("answer: second request")
      expect(frame().split("Some skills did not load")).toHaveLength(2)
      expect(frame().split("Python skills unavailable")).toHaveLength(2)
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
      screen.dispose()
    }
    expect(calls).toHaveLength(2)
    expect(readFileSync(mark, "utf8")).toBe("once")
    expect(existsSync(forbidden)).toBe(false)
    const ui = notices(f, "skill_problems")
    expect(ui).toHaveLength(1)
    expect(ui[0]!.payload.text).toContain(join(invalid, "SKILL.md"))
    expect(ui[0]!.payload.text).toContain("shadowed by user")
    expect(ui[0]!.payload.text).not.toContain("hidden-kit")
    expect(notices(f, "python_skills_unavailable").map(e => e.payload.details)).toEqual([{ skills: ["broken-kit"] }])
    for (const body of calls) {
      expect(body.instructions.split("[python-skills-unavailable]")).toHaveLength(2)
      expect(body.instructions).toContain("missing_pylon_dependency")
      expect(body.instructions).toContain("working-kit as working_kit")
      expect(body.instructions).not.toContain("hidden-kit")
      expect(JSON.stringify(body)).not.toContain("bad-yaml")
      expect(JSON.stringify(body)).not.toContain("shadowed by user")
      expect(JSON.stringify(body.input)).not.toContain("[python-skills-unavailable]")
    }
    expect((await inspect(f)).text).toBe(calls.at(-1)!.instructions)
    await cell(f, `assert working_kit.answer == 42
try:
    broken_kit.run()
except ImportError as exc:
    assert "missing_pylon_dependency" in str(exc)
else:
    raise AssertionError("broken skill succeeded")`)
    await f.restart()
    await f.snapshot("session.attach", { session_id })
    expect(notices(f, "skill_problems")).toHaveLength(1)
    expect(notices(f, "python_skills_unavailable")).toHaveLength(0)
    await f.prompt("resumed")
    expect(notices(f, "skill_problems")).toHaveLength(1) // replay only
    expect(notices(f, "python_skills_unavailable")).toHaveLength(1)
    expect(calls.at(-1)!.instructions.split("[python-skills-unavailable]")).toHaveLength(2)
    writeFileSync(join(broken, "src", "broken_kit", "__init__.py"), "answer = 43")
    await f.restart()
    await f.snapshot("session.attach", { session_id })
    await f.prompt("fixed")
    expect(notices(f, "python_skills_unavailable")).toHaveLength(0)
    expect(calls.at(-1)!.instructions).toContain("broken-kit as broken_kit")
    expect(JSON.stringify(calls.at(-1))).not.toContain("missing_pylon_dependency")
    await cell(f, "assert broken_kit.answer == 43")
  }))
}, 40_000)

test("a retry reopens the harness gate without deleting quoted text or polluting compaction", async () => {
  await withSessionDaemon(async f => {
    const settings = join(f.home, "settings.json")
    const toggle = (enabled: boolean) => writeFileSync(settings, JSON.stringify({ harnessRefinements: enabled }))
    await capture(f, async calls => {
      const session_id = "digest-boundaries"
      await f.snapshot("session.create", { session_id })
      await f.request("mode.set", { mode: "full_access" }, "mode.changed")
      expect((await inspect(f)).text).not.toContain("[harness-digest]")
      await cell(f, 'harness.create_memory("Hint", "PRIVATE-FIXTURE", id="hint")')
      const quote = "quote [harness-digest] and </harness_state> verbatim"
      await f.prompt(quote)
      expect(calls).toHaveLength(2)
      expect(calls[0]!.instructions.split("[harness-digest]")).toHaveLength(2)
      expect(calls[0]!.instructions).toContain("PRIVATE-FIXTURE")
      expect(calls[1]!.instructions).not.toContain("[harness-digest]")
      expect(JSON.stringify(calls[1])).not.toContain("PRIVATE-FIXTURE")
      expect(calls[1]!.input).toEqual(calls[0]!.input)
      expect(calls[1]!.input.at(-1)?.content).toBe(quote)
      toggle(true)
      await f.prompt("enabled again")
      expect(calls.at(-1)!.instructions.split("PRIVATE-FIXTURE")).toHaveLength(2)
      await Promise.all([f.waitForIdle(), f.request("compact.run", {}, "compact.summary")])
      expect(JSON.stringify(calls.at(-1))).not.toContain("PRIVATE-FIXTURE")
      await f.prompt("after compact")
      expect(calls.at(-1)!.instructions.split("PRIVATE-FIXTURE")).toHaveLength(2)
      expect(JSON.stringify(calls.at(-1)!.input)).not.toContain("PRIVATE-FIXTURE")
      toggle(false)
      await f.restart()
      await f.snapshot("session.attach", { session_id })
      await f.prompt("resume disabled")
      expect(JSON.stringify(calls.at(-1))).not.toContain("PRIVATE-FIXTURE")
      expect(f.replay.some(e => e.type === "system.notice" && String(e.payload.text).includes("PRIVATE-FIXTURE"))).toBe(false)
    }, () => toggle(false))
  })
}, 35_000)

test("Prime import keeps typed diagnostics out of model history and preserves user quotes", async () => {
  await withSessionDaemon(async f => {
    const file = join(f.ws, "messages.jsonl")
    const lines = [
      { type: "session", id: "prime", version: 3, cwd: f.ws },
      { type: "message", id: "u", parentId: null, message: { role: "user", content: "[harness-digest] user literal" } },
      { type: "custom_message", id: "d", parentId: "u", customType: "harness_digest", display: false, content: "FOREIGN-STATE" },
      { type: "custom_message", id: "p", parentId: "d", customType: "skill_problems", content: "OLD-WARNING" },
      { type: "custom_message", id: "o", parentId: "p", customType: "refinement_outcome", content: "OLD-OUTCOME" },
      { type: "message", id: "n", parentId: "o", message: { role: "custom", customType: "refinement_notice", content: "FOREIGN-NOTE" } },
      { type: "custom_message", id: "k", parentId: "n", customType: "python_skills_unavailable", details: { skills: ["unknown"] }, content: "OLD-KERNEL" },
    ].map(entry => JSON.stringify(entry)).join("\n")
    writeFileSync(file, lines)
    writeFileSync(join(f.home, "settings.json"), '{"harnessRefinements":false}')
    await f.snapshot("session.create")
    await f.snapshot("session.import", { path: file })
    await f.prompt("continue from the file")
    const history = JSON.stringify(f.modelInputs.at(-1))
    expect(history).toContain("[harness-digest] user literal")
    for (const privateRow of ["FOREIGN-STATE", "FOREIGN-NOTE", "OLD-WARNING", "OLD-OUTCOME", "OLD-KERNEL"]) {
      expect(history).not.toContain(privateRow)
    }
    expect(notices(f, "skill_problems")[0]?.payload.text).toBe("OLD-WARNING")
    expect(notices(f, "python_skills_unavailable")[0]?.payload.details).toEqual({ skills: ["unknown"] })
    expect(JSON.stringify(f.replay)).not.toContain("FOREIGN-STATE")
    expect(readFileSync(file, "utf8")).toBe(lines)
  })
}, 20_000)

test("a session factory contributes only its synopsis to the live harness digest", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "factory-synopsis" })
    await f.request("factory.control", { action: "enable" }, "factory.activity")
    await cell(f, 'entry = harness.create_factory("Checks", "Factory hint", id="checks", dag={"nodes":[{"id":"test","subagent":{"prompt":"NODE-BODY"}}]})')
    const preview = await inspect(f)
    expect(preview.text).toContain("factory [local:checks]")
    expect(preview.text).toContain("Factory hint")
    expect(preview.text).not.toContain("NODE-BODY")
    await cell(f, 'assert harness.delete_factory("checks")')
    expect((await inspect(f)).text).not.toContain("[harness-digest]")
    expect(f.modelInputs).toEqual([])
  })
}, 20_000)
