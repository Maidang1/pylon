import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { mkdirSync, readFileSync, readdirSync, realpathSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

function prime(cwd: string) {
  const timestamp = "2026-01-01T00:00:00.000Z"
  return [
    { type: "session", version: 3, id: "foreign", cwd },
    { type: "message", id: "u1", parentId: null, message: { role: "user", content: "before compact" } },
    { type: "message", id: "u2", parentId: "u1", message: { role: "user", content: [{ type: "text", text: "imported question" }] } },
    { type: "message", id: "side", parentId: "u1", message: { role: "user", content: "sibling must stay out" } },
    { type: "compaction", id: "c", parentId: "u2", firstKeptEntryId: "u2", summary: "saved summary", tokensBefore: 100 },
    { type: "message", id: "a", parentId: "c", message: { role: "assistant", content: [
      { type: "toolCall", id: "t", name: "python_repl", arguments: { code: "raise RuntimeError('never run')" } },
    ] } },
    { type: "message", id: "t", parentId: "a", message: { role: "toolResult", toolName: "python_repl", toolCallId: "t", content: [{ type: "text", text: "prior output" }] } },
    { type: "branch_summary", id: "b", parentId: "t", fromId: "side", summary: "branch context" },
    { type: "message", id: "done", parentId: "b", message: { role: "assistant", content: [{ type: "text", text: "saved answer <script>" }] } },
    { type: "session_info", id: "name", parentId: "done", name: "Imported project" },
  ].map(entry => JSON.stringify({ ...entry, timestamp })).join("\n") + "\n"
}

function environment({ home, bin }: Fixture) {
  return { ...process.env, HOME: join(home, ".."), PYLON_HOME: home, PYLON_SOCK: join(home, "../daemon.sock"), PYLON_DAEMON_BIN: bin }
}

async function cli(f: Fixture, args: string[], ok = true, env = environment(f)) {
  const proc = Bun.spawn([cliBinary, ...args], { cwd: f.ws, env, stdout: "pipe", stderr: "pipe", stdin: "ignore" })
  const [out, err, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited])
  expect(code === 0, args.join(" ") + "\n" + err + out).toBe(ok)
  return (ok ? out : err).trim()
}

test("Prime file import replays only the selected branch and uses the retained model context after restart", async () => {
  await withSessionDaemon(async f => {
    const file = join(f.ws, "saved chat.jsonl")
    const source = prime(f.ws)
    writeFileSync(file, source)
    await f.snapshot("session.create", { session_id: "foreign" })
    await f.prompt("local unrelated")
    f.replay.length = 0
    const imported = await f.snapshot("session.import", { path: "saved chat.jsonl" })
    expect(imported.session_id).not.toBe("foreign")
    expect(imported.payload).toMatchObject({ title: "Imported project", turn_count: 2, kernel_alive: false })
    expect(f.replay.some(e => e.type === "ptc.exec_start")).toBe(false)
    const all = (await f.request("session.copy", { scope: "all" }, "session.copied")).payload.text
    for (const visible of ["before compact", "imported question", "saved summary", "prior output", "branch context", "saved answer"]) expect(all).toContain(visible)
    expect(all).not.toContain("sibling must stay out")
    await f.restart()
    await f.snapshot("session.attach", { session_id: imported.session_id })
    await f.prompt("continue")
    const history = JSON.stringify(f.modelInputs.at(-1))
    for (const visible of ["saved summary", "imported question", "prior output", "branch context", "saved answer"]) expect(history).toContain(visible)
    for (const hidden of ["before compact", "sibling must stay out", "local unrelated", "function_call"]) expect(history).not.toContain(hidden)
    const previous = readdirSync(join(f.home, "sessions")).sort()
    writeFileSync(join(f.ws, "broken.jsonl"), source.replace('"parentId":"done"', '"parentId":"missing"'))
    expect((await f.request("session.import", { path: "broken.jsonl" }, "error")).payload.message).toContain("MissingSessionParent")
    expect(readdirSync(join(f.home, "sessions")).sort()).toEqual(previous)
    expect(readFileSync(file, "utf8")).toBe(source)
  })
}, 30_000)

test("offline file export, repeated path resume, explicit cwd, fork by path and ID, and managed journal resume", async () => {
  await withSessionDaemon(async f => {
    const project = join(f.ws, "saved-project")
    mkdirSync(project)
    const source = prime(project)
    const file = join(f.ws, "exchange.jsonl")
    writeFileSync(file, source)
    const offline = { ...environment(f), PYLON_DAEMON_BIN: "/nonexistent/pylond", PYLON_SOCK: join(f.ws, "unused.sock") }
    const html = await cli(f, ["session", "export", "exchange.jsonl"], true, offline)
    const rendered = readFileSync(html, "utf8")
    expect(rendered).toContain("saved answer &lt;script&gt;")
    expect(rendered).not.toContain("sibling must stay out")
    expect(await cli(f, ["session", "export", file, html], false, offline)).toContain("PathAlreadyExists")
    expect(readFileSync(html, "utf8")).toBe(rendered)
    const converted = await cli(f, ["session", "export", file, "copy.jsonl"], true, offline)
    expect(JSON.parse(readFileSync(converted, "utf8").split("\n")[0]!)).toMatchObject({ format: "pylon-session", version: 2 })
    const fresh = await cli(f, ["session", "import", converted])
    const run = async (...args: string[]) => JSON.parse((await cli(f, args)).split("\n")[0]!).session_id as string
    const first = await run("--resume", "exchange.jsonl", "-p", "--jsonl", "continued once")
    expect(first).not.toBe(fresh)
    const workspace = async (id: string) => realpathSync(JSON.parse(await cli(f, ["session", "status", id, "--json"])).workspace)
    expect(await workspace(first)).toBe(realpathSync(project))
    await f.restart()
    expect(await run("exec", "--resume", file, "--jsonl", "continued again")).toBe(first)
    expect(f.modelInputs.at(-1)!.map(i => i.content)).toContain("answer: continued once")
    const copied = await run("--fork", file, "-p", "--jsonl", "different path")
    expect(copied).not.toBe(first)
    expect(f.modelInputs.at(-1)!.map(i => i.content)).not.toContain("continued once")
    expect(await workspace(copied)).toBe(realpathSync(f.ws))
    const copiedById = await run("--fork", first, "-p", "--jsonl", "copied by id")
    expect(copiedById).not.toBe(first)
    expect(await workspace(copiedById)).toBe(realpathSync(f.ws))
    expect(f.modelInputs.at(-1)!.map(i => i.content)).toContain("continued again")
    const managed = join(f.home, "sessions", first + ".jsonl")
    expect(await run("--resume", managed, "-p", "--jsonl", "by path")).toBe(first)
    expect(await run("--resume", first, "-p", "--jsonl", "by id")).toBe(first)
    const md = await cli(f, ["session", "export", managed, "from-journal.md"], true, offline)
    expect(readFileSync(md, "utf8")).toContain("answer: by id")
    expect(readFileSync(file, "utf8")).toBe(source)
    const missing = join(f.ws, "moved.jsonl")
    writeFileSync(missing, prime(join(f.ws, "gone")))
    expect(await cli(f, ["--resume", missing, "-p", "failed"], false)).toContain("--cwd")
    expect(await run("--cwd", f.ws, "--resume", missing, "-p", "--jsonl", "here")).not.toBe(first)
  })
}, 40_000)

for (const commandName of ["--resume", "agents"]) test(`bare ${commandName} opens the session browser and TUI /import accepts a Prime file`, async () => {
  await withSessionDaemon(async f => {
    writeFileSync(join(f.ws, "saved chat.jsonl"), prime(f.ws))
    await f.snapshot("session.create", { session_id: "initial" })
    await f.prompt("initial question")
    const screen = new Terminal({ cols: 120, rows: 38, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, commandName], {
      cwd: f.ws, env: { ...environment(f), TERM: "xterm-256color" },
      terminal: { cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    async function visible(text: string, expected = true) {
      const start = Date.now()
      while (true) {
        const buffer = screen.buffer.active
        const frame = Array.from({ length: screen.rows }, (_, i) => buffer.getLine(buffer.viewportY + i)?.translateToString(true)).join("\n")
        if (frame.includes(text) === expected) return
        if (proc.exitCode != null || Date.now() - start > 6000) throw Error("Missing " + text + "\n" + frame)
        await Bun.sleep(20)
      }
    }
    try {
      await visible("Search sessions")
      await visible("initial question")
      proc.terminal!.write("\r")
      await visible("answer: initial question")
      const command = commandName === "agents" ? "/resume 'saved chat.jsonl'" : "/import 'saved chat.jsonl'"
      proc.terminal!.write("\x1b[200~" + command + "\x1b[201~")
      await visible("› " + command)
      proc.terminal!.write("\r")
      await visible("saved answer")
      if (commandName === "--resume") {
        const list = "/import --list-branches 'saved chat.jsonl'"
        proc.terminal!.write("\x1b[200~" + list + "\x1b[201~")
        await visible("› " + list)
        proc.terminal!.write("\r")
        await visible("Import branch (2)")
        await visible("sibling must stay out")
        // The active leaf is selected by default. Move to its sibling.
        proc.terminal!.write("\x1b[A\r")
        await visible("Opened an independent session")
        await visible("sibling must stay out")
        await visible("saved answer", false)
        const all = "/import --all-branches 'saved chat.jsonl'"
        proc.terminal!.write("\x1b[200~" + all + "\x1b[201~")
        await visible("› " + all)
        proc.terminal!.write("\r")
        await visible("sibling must stay out", false)
        await visible("saved answer")
        await visible("Opened an independent session")
        proc.terminal!.write("\x1b[200~/tree\x1b[201~")
        await visible("› /tree")
        proc.terminal!.write("\r")
        await visible("Conversation branches (3) [user-only]")
        await visible("imported question")
        await visible("sibling must stay out")
      }
      expect(f.modelInputs).toHaveLength(1)
    } finally {
      proc.kill()
      await proc.exited
      proc.terminal?.close()
      screen.dispose()
    }
  })
}, 30_000)

test("Prime branches list offline, select by ID and persist cross-branch labels without checkpoints", async () => {
  await withSessionDaemon(async f => {
    const name = "branches.jsonl"
    const file = join(f.ws, name)
    const timestamp = "2026-01-01T00:00:01.000Z"
    const source = prime(f.ws) + [
      { id: "l1", parentId: "name", targetId: "side", label: "old" },
      { id: "l2", parentId: "l1", targetId: "side", label: "备选" },
      { id: "l3", parentId: "l2", targetId: "u1", label: "cleared" },
      { id: "l4", parentId: "l3", targetId: "u1" },
      { id: "l5", parentId: "l4", targetId: "u2", label: "kept question" },
      { id: "l6", parentId: "l5", targetId: "done", label: "answer" },
      { id: "l7", parentId: "l6", targetId: "c", label: "summary" },
      { id: "l8", parentId: "l7", targetId: "t", label: "result" },
    ].map(entry => JSON.stringify({ type: "label", timestamp, ...entry })).join("\n") + "\n"
    writeFileSync(file, source)
    const offline = { ...environment(f), PYLON_DAEMON_BIN: "/nonexistent/pylond", PYLON_SOCK: join(f.ws, "unused.sock") }
    const args = ["session", "import", name]
    const list = [...args, "--list-branches"]
    const { branches } = JSON.parse(await cli(f, [...list, "--json"], true, offline))
    expect(branches).toHaveLength(2)
    expect(branches[0]).toEqual({ id: "side", active: false, preview: "sibling must stay out", labels: [{ target_id: "side", label: "备选", timestamp }] })
    expect(branches[1]).toMatchObject({ id: "name", active: true, preview: "saved answer <script>" })
    expect(await cli(f, list, true, offline)).toContain("* name")
    expect(await cli(f, [...list, "--branch", "side"], false, offline)).toContain("separately")
    expect(f.modelInputs).toHaveLength(0)
    const active = await cli(f, args)
    const chosen = await cli(f, [...args, "--branch", branches[0].id])
    expect(chosen).not.toBe(active)
    const previous = readdirSync(join(f.home, "sessions")).sort()
    expect(await cli(f, [...args, "--branch=missing"], false)).toContain("UnknownPrimeBranch")
    expect((await f.request("session.import", { path: name, branch_id: "side", resume: true }, "error")).payload.message).toContain("BranchOnlyForCopy")
    expect(readdirSync(join(f.home, "sessions")).sort()).toEqual(previous)
    await f.restart()
    const labeled = async (session_id: string) => {
      expect((await f.snapshot("session.attach", { session_id })).payload.kernel_alive).toBe(false)
      const entries = (await f.request("session.tree", {}, "session.tree_result")).payload.entries as { label: string | null, text: string }[]
      return Object.fromEntries(entries.filter(e => e.label).map(e => [e.label, e.text]))
    }
    expect(await labeled(active)).toEqual({ "kept question": "imported question", answer: "saved answer <script>", summary: "saved summary", result: expect.stringContaining("prior output") })
    expect(await labeled(chosen)).toEqual({ "备选": "sibling must stay out" })
    const rows = readFileSync(join(f.home, "sessions", chosen + ".jsonl"), "utf8").trim().split("\n").map(row => JSON.parse(row))
    for (const row of rows.filter(r => r.type === "turn")) {
      expect(row).not.toHaveProperty("files")
      expect(row).not.toHaveProperty("kernel")
    }
    await f.prompt("continue side")
    const history = JSON.stringify(f.modelInputs.at(-1))
    for (const included of ["before compact", "sibling must stay out"]) expect(history).toContain(included)
    for (const excluded of ["saved summary", "imported question", "saved answer", "备选"]) expect(history).not.toContain(excluded)
    expect(readFileSync(file, "utf8")).toBe(source)
  })
}, 30_000)
