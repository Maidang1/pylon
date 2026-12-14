import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { existsSync, mkdirSync, readdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]
function options(f: Fixture) {
  const env = { ...process.env, HOME: join(f.home, ".."), PYLON_HOME: f.home, PYLON_DAEMON_BIN: f.bin, PYLON_SOCK: join(f.home, "../daemon.sock"), TERM: "xterm-256color", COLORTERM: "truecolor" }
  return { env, cwd: f.ws }
}

async function cli(f: Fixture, ...args: string[]) {
  const child = Bun.spawn([cliBinary, ...args], { ...options(f), stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 20000 })
  const [code, out, err] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()])
  if (code !== 0) throw Error(args[0] + ": " + err + out)
  return { out, err }
}

test("command help resolves groups and aliases without starting a model request", async () => {
  await withSessionDaemon(async f => {
    expect((await cli(f, "help", "factory", "export")).out).toContain("factory export NAME --out FILE")
    expect((await cli(f, "help", "schedule", "add")).out).toContain("add AGENT")
    expect((await cli(f, "help", "agents")).out).toContain("agents")
    expect((await cli(f, "help", "config")).out).toContain("enable|disable|toggle")
    expect((await cli(f, "help")).out).toEqual((await cli(f, "--help")).out)
    expect((await cli(f, "--help", "factory", "run")).out).toContain("factory run NAME|PATH")
    expect(f.modelInputs).toEqual([])
  })
})

test("a launch profile controls the existing daemon, without saving its provider secrets or leaking into a normal client", async () => {
  await withSessionDaemon(async f => {
    const calls: { model: string; reasoning?: { effort: string }; instructions: string; key: string | null }[] = []
    const mock = Bun.serve({ port: 0, hostname:"127.0.0.1", async fetch(req) {
      calls.push({ ...await req.json() as typeof calls[number], key: req.headers.get("Authorization") })
      const stream = [
        { type: "response.output_text.delta", delta: "ok" },
        { type: "response.completed", response: { usage: { input_tokens: 1, output_tokens: 2 } } },
      ]
      return new Response(stream.map(ev => "data: " + JSON.stringify(ev) + "\n\n").join(""), {headers: {"content-type":"text/event-stream"}})
    } })
    try {
      await f.request("config.set", { base_url: mock.url.href + "v1", api_key: "default-token" }, "config.snapshot")
      const config = join(f.home, "config.json")
      const before = readFileSync(config,"utf8")
      writeFileSync(join(f.ws, "AGENTS.md"), "local-workspace-instructions")
      const skill = join(f.ws, "extra-skill")
      mkdirSync(skill)
      writeFileSync(join(skill, "SKILL.md"), "---\nname: extra-skill\ndescription: extra-only\n---\nInclude extra work")
      const template = join(f.ws,"test-template.md")
      writeFileSync(template,"---\ndescription: Single template\n---\nInspect $ARGUMENTS")
      const flags = ["-ns", "-np", "--skill", skill, "--prompt-template", template]
      const skills = JSON.parse((await cli(f, "skills", "--json", ...flags)).out)
      expect(skills.skills.map((r: { name: string }) => r.name).sort()).toEqual(["extra-skill","test-template"])
      const args = ["--system-prompt", "alternate-system", "--append-system-prompt", "append-first", "--append-system-prompt", "append-second", "-nc"]
      const ruleFile = join(f.home, "model-prompts.toml")
      const rules = [
        '[[rule]]', 'match = ["responses/sPec*"]', 'files = ["project.md"]',
        '[[rule]]', 'match = ["special"]', 'files = ["project.md", "notes.md"]',
      ].join("\n")
      writeFileSync(join(f.home, "project.md"), "模型指令 🧪")
      writeFileSync(join(f.home, "notes.md"), "per-model-notes")
      writeFileSync(ruleFile, rules + '\n[[rule]]\nmatch = ["other"]\nfiles = ["../escape.md"]')
      const inspect = async () => JSON.parse((await cli(f,"prompt", "--json","--model","special",...args,...flags)).out)
      const invalid = await inspect()
      expect(invalid.diagnostics.join(" ")).toContain("model-prompts.toml")
      expect(invalid.prompt).not.toContain("模型指令")
      writeFileSync(ruleFile, rules)
      const prompt = await inspect()
      expect(prompt.prompt).toEqual(prompt.text)
      expect(prompt.text.split("模型指令 🧪")).toHaveLength(2)
      expect(prompt.text).toContain("模型指令 🧪\n\nper-model-notes")
      expect(prompt.segments.map((s: {name: string}) => s.name)).toContain("model")
      expect(prompt.segments.reduce((n: number, s: {chars: number}) => n + s.chars, 0)).toBe(Array.from(prompt.text).length)
      expect(Buffer.from(prompt.text).subarray(0, prompt.cachedPrefixLen).toString().trimEnd()).toEndWith("per-model-notes")
      expect(prompt.text).toStartWith("alternate-system")
      expect(prompt.text).toContain("append-first\n\nappend-second")
      expect(prompt.text).not.toContain("local-workspace-instructions")
      expect(prompt.text).toContain("extra-skill")
      const {err} = await cli(f,"--verbose","--provider","openai","--api-key","private-override","--model","special","--thinking","high",...args,"-p","hello")
      expect(err).toContain(f.ws)
      expect(err).not.toContain("private-override")
      await cli(f,"exec","hello again")
      expect(calls).toHaveLength(2)
      expect(calls[0]).toMatchObject({model:"special",reasoning:{effort:"high"},key:"Bearer private-override"})
      expect(calls[0]!.instructions).toContain("alternate-system")
      expect(calls[0]!.instructions).toContain("模型指令 🧪\n\nper-model-notes")
      expect(calls[1]!.instructions).not.toContain("per-model-notes")
      expect(calls[1]).toMatchObject({model:"mock",key:"Bearer default-token"})
      expect(calls[1]!.instructions).toContain("local-workspace-instructions")
      expect(calls[1]!.instructions).not.toContain("alternate-system")
      expect(readFileSync(config,"utf8")).toBe(before)
      for (const path of readdirSync(join(f.home,"sessions"))) {
        if (path.endsWith(".jsonl")) expect(readFileSync(join(f.home,"sessions",path),"utf8")).not.toContain("private-override")
      }
    } finally { mock.stop(true) }
  })
}, 50000)

test("session model changes stay on the connection and replace the launch credential when switching profiles", async () => {
  await withSessionDaemon(async f => {
    const seen: [string | null, string][] = []
    const server = Bun.serve({ hostname:"127.0.0.1", port:0, async fetch(req) {
      const body = await req.json() as {model:string, input: Array<{content:string}>}
      seen.push([req.headers.get("authorization"), body.model])
      const events = [
        { type:"response.output_text.delta", delta:"answer: " + body.input.at(-1)?.content },
        { type:"response.completed", response:{} },
      ]
      return new Response(events.map(ev => "data: " + JSON.stringify(ev) + "\n\n").join(""), { headers: {"content-type":"text/event-stream"} })
    }})
    try {
      const saved = (access:string) => ({type:"api_key", provider:"responses", base_url:server.url.origin, model:"starter", grant:{access}})
      writeFileSync(join(f.home, "provider-auth.json"), JSON.stringify({ credentials:{ blue:saved("blue-mock"), green:saved("green-mock") } }))
      const config = join(f.home,"config.json")
      const original = readFileSync(config,"utf8")
      await f.request("workspace.select", { path:f.ws, launch:{ provider:"blue", api_key:"one-off-session-token" } }, "workspace.selected")
      await f.snapshot("session.create", {session_id:"isolated"})
      const settings = await f.request("config.set", {model:"fine-tuned", reasoning_effort:"low", session_only:true}, "config.snapshot")
      expect(settings.payload).toMatchObject({provider_id:"blue", launch_key:true, model:"fine-tuned", api_key_masked:"****"})
      await f.prompt("one")
      const changed = await f.request("config.set", {provider:"green", session_only:true}, "config.snapshot")
      expect(changed.payload).toMatchObject({provider_id:"green", model:"starter", reasoning_effort:"default"})
      expect(changed.payload.launch_key).toBeFalsy()
      await f.prompt("two")
      await f.snapshot("session.create", {session_id:"same-client"})
      await f.prompt("three")
      expect(seen).toEqual([["Bearer one-off-session-token", "fine-tuned"], ["Bearer green-mock","starter"], ["Bearer green-mock","starter"]])
      expect(readFileSync(config,"utf8")).toEqual(original)
      expect(JSON.stringify(f.replay)).not.toContain("one-off-session-token")
    } finally { server.stop(true) }
  })
}, 30_000)

test("a model switch replaces the frozen prompt on the next inspection and turn", async () => {
  await withSessionDaemon(async f => {
    writeFileSync(join(f.home, "model-prompts.toml"), [
      '[[rule]]', 'match = ["responses/mock"]', 'files = ["a.md"]',
      '[[rule]]', 'match = ["responses/second"]', 'files = ["b.md"]',
    ].join("\n"))
    writeFileSync(join(f.home, "a.md"), "model-a-guidance")
    writeFileSync(join(f.home, "b.md"), "model-b-guidance")
    const inspect = async () => String((await f.request("prompt.inspect", {}, "prompt.instructions")).payload.text)
    await f.snapshot("session.create", {session_id: "switch-model"})
    await f.prompt("first")
    writeFileSync(join(f.home, "a.md"), "edited-mid-turn")
    expect(await inspect()).toContain("model-a-guidance")
    await f.request("config.set", {model:"second"}, "config.snapshot")
    expect(await inspect()).toContain("model-b-guidance")
    await f.prompt("second")
    writeFileSync(join(f.home, "b.md"), "edited-after-turn")
    expect(await inspect()).toContain("model-b-guidance")
    expect(await inspect()).not.toContain("model-a-guidance")
  })
}, 25_000)

test("shipped model guidance can be overridden and referenced from the user rule map", async () => {
  await withSessionDaemon(async f => {
    const inspect = async (model: string) => JSON.parse((await cli(f, "prompt", "--model", model, "--json", "-ns", "-np")).out)
    const first = await inspect("z-ai/glm-5.3-fast")
    expect(first.prompt).toContain("await rlm.bash(command)")
    writeFileSync(join(f.home, "bash-over-subprocess.md"), "our shell rules")
    expect((await inspect("z-ai/glm-5.3")).prompt).toContain("our shell rules")
    writeFileSync(join(f.home, "model-prompts.toml"), '[[rule]]\nmatch=["*"]\nfiles=["./bash-over-subprocess.md", "neon-async-v2.md"]')
    const resolved = await inspect("z-ai/glm-5.3-fast:high")
    expect(resolved.diagnostics).toEqual([])
    expect(resolved.prompt.split("our shell rules")).toHaveLength(2)
    expect(resolved.prompt).toContain("top-level await")
    expect(resolved.prompt.indexOf("our shell rules")).toBeLessThan(resolved.prompt.indexOf("top-level await"))
  })
}, 25000)

test("custom session directories keep shared settings, and --no-session leaves no saved chat", async () => {
  await withSessionDaemon(async f => {
    const dir = join(f.ws, "logs")
    const pidFile = join(dir,"pylond.sock.pid")
    const saved = () => readdirSync(join(f.home, "sessions")).filter(path => path.endsWith(".jsonl"))
    try {
      const before = saved()
      expect((await cli(f,"--no-session","-p","once")).out).toContain("answer: once")
      expect((await cli(f,"--session-dir",dir,"exec","saved")).out).toContain("answer: saved")
      expect(readdirSync(dir).filter(name => name.endsWith(".jsonl"))).toHaveLength(1)
      expect(saved()).toEqual(before)
      expect(existsSync(join(dir,"config.json"))).toBe(false)
      expect((await cli(f,"--session-dir",dir,"list","--json")).out).toContain("saved")
    } finally {
      if (existsSync(pidFile)) {
        process.kill(Number(readFileSync(pidFile,"utf8")), "SIGTERM")
        for (let i=0; i<120 && existsSync(pidFile); i++) await Bun.sleep(25)
      }
    }
  })
}, 30000)

test("custom themes, literal -- prompt and private TUI use the real terminal", async () => {
  await withSessionDaemon(async f => {
    writeFileSync(join(f.ws, "palette.json"),JSON.stringify({name:"local-ink",vars:{hot:"#1687a3"},colors:{accent:"hot",text:"#eeeeee"}}))
    writeFileSync(join(f.ws, "other.json"), JSON.stringify({name:"other-palette",colors:{accent:"#ee9911"}}))
    const screen = new Terminal({ cols: 128, rows: 40, allowProposedApi: true })
    const proc = Bun.spawn([cliBinary,"--no-session","--no-themes","--theme","other.json","--theme","palette.json","--","!literal"],{
      ...options(f),terminal:{cols:128,rows:40,data(_tty, bytes) {screen.write(bytes)}},
    })
    const tty = proc.terminal!
    const frame = () => Array.from({length:screen.rows},(_,i) => screen.buffer.active.getLine(screen.buffer.active.viewportY+i)?.translateToString(true)).join("\n")
    async function shown(text:string) {
      const start = Date.now()
      while (!frame().includes(text)) {
        if (proc.exitCode != null || Date.now()-start>8000) throw Error("Expected " + text + "\n" + frame())
        await Bun.sleep(20)
      }
    }
    try {
      await shown("answer: !literal")
      tty.write("\x1b[200~/theme\x1b[201~")
      await shown("› /theme")
      tty.write("\r")
      await shown("Custom theme")
      await shown("other-palette")
      tty.write("\r")
      await shown("Theme: local-ink")
      const logs = join(f.home, "logs")
      mkdirSync(logs, {recursive: true})
      writeFileSync(join(logs,"a.log"), "private-content")
      tty.write("\x1b[200~/logs\x1b[201~")
      await shown("› /logs")
      tty.write("\r")
      await shown("Directory:")
      await shown("a.log")
      expect(frame()).not.toContain("private-content")
      writeFileSync(join(logs,"b.log"), "new log")
      tty.write("r")
      await shown("b.log")
      tty.write("\x1b")
      await Bun.sleep(110)
      tty.write("\x1b[200~/detach\x1b[201~")
      await shown("› /detach")
      tty.write("\r")
      expect(await proc.exited).toBe(0)
      expect(readdirSync(join(f.home,"sessions")).filter(name => name.endsWith(".jsonl"))).toEqual([])
    } finally {
      if (proc.exitCode == null) proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
  })
}, 25000)
