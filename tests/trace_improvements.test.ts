import { expect, test } from "bun:test"
import { once } from "node:events"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs"
import { createServer } from "node:net"
import { join } from "node:path"
import { createInterface } from "node:readline"
import { cliBinary } from "./helpers/cli"

// The socket serves raw journal entries. The installed CLI does all ancestry
// selection, call pairing, analysis, extraction and filesystem operations.
const secret = "private-token-never-render"
const session = secret + "-root"

test("trace improve exposes review help and rejects incomplete install flags before querying the daemon", () => {
  const run = (...args: string[]) => Bun.spawnSync([cliBinary, "trace", ...args])
  const help = run("improve", "--help")
  expect(help.exitCode).toBe(0)
  expect(help.stdout.toString()).toContain("--install <review-id>")
  for (const args of [["improve", "--install"], ["improve", "--install", "--json"], ["scan", "--install", "id"], ["improve", "--no-open"]]) {
    expect(run(...args).exitCode).not.toBe(0)
  }
})

function journal() {
  const entries: Record<string, unknown>[] = []
  let leaf: number | null = null
  function add(data: object) {
    const id = entries.length + 1
    entries.push({ id, parent_id: leaf, ts_ms: id, ...data })
    leaf = id
    return id
  }
  const event = (event: string, payload: object) => add({ type: "event", event, payload })
  function turn(exit: number, edit = true) {
    const start = add({ type: "turn", label: secret })
    const id = String(start)
    event("user.message", { text: secret })
    event("ptc.exec_start", { id, code: secret })
    const host = (tool: string, summary: string, extra = {}) => event("host.call", { exec_id: id, tool, ok: true, summary, ...extra })
    host("fs.read", secret + ".ts")
    host("fs.read", secret + ".ts")
    if (edit) host("edit.replace", secret + ".ts")
    host("rlm.spawn", secret)
    host("rlm.collect", secret)
    host("sh.run", "bun test " + secret, { exit_code: exit })
    event("ptc.exec_end", { id, ok: true, stdout: secret.repeat(60) })
    event("turn.outcome", { outcome: exit ? "failed" : "completed" })
  }
  turn(0)
  const kept = leaf
  turn(0)
  leaf = kept // a forked-away second success cannot promote a draft
  turn(0)
  turn(0, false)
  const compact = add({ type: "compaction", summary: secret, before_bytes: 20, after_bytes: 40 })
  turn(1)
  return { entries, compact, turn }
}

test("trace improve previews only verified current-branch workflows and installs exactly reviewed bytes", async () => {
  const root = mkdtempSync("/tmp/pylon-improvements-")
  const path = join(root, "d.sock")
  const home = join(root, "home")
  const ws = join(root, "workspace")
  const project = join(ws, ".pylon")
  mkdirSync(home)
  mkdirSync(ws)
  const trace = journal()
  const daemon = createServer(socket => {
    createInterface({ input: socket }).on("line", line => {
      const { type } = JSON.parse(line)
      const send = (type: string, payload: object) => socket.write(JSON.stringify({ type, seq: 0, payload }) + "\n")
      switch (type) {
        case "workspace.select": send("workspace.selected", { session_trace: true }); break
        case "session.list": send("session.list_result", {
          sessions: [{ id: session, title: secret, children: [{ name: secret, session_id: secret, parent_session_id: session, status: "done" }] }],
        }); break
        case "session.trace": send("session.trace_result", { entries: trace.entries }); break
        default: throw new Error("Unexpected write or attachment " + type)
      }
    })
  })
  const run = async (...args: string[]) => {
    const proc = Bun.spawn([cliBinary, "--cwd", ws, "trace", "improve", ...args], {
      cwd: root, env: { ...process.env, HOME: root, PYLON_HOME: home, PYLON_SOCK: path }, stdout: "pipe", stderr: "pipe",
    })
    const [code, out, err] = await Promise.all([proc.exited, new Response(proc.stdout).text(), new Response(proc.stderr).text()])
    expect(out + err).not.toContain(secret)
    return { code, out, err }
  }
  try {
    daemon.listen(path)
    await once(daemon, "listening")
    const preview = await run("--json")
    expect(preview.code).toBe(0)
    const { sessions: [report], skills } = JSON.parse(preview.out)
    const rules = report.hints.map((h: { rule: string }) => h.rule)
    for (const rule of ["repeated_read", "duplicate_output", "repeated_task", "unsuccessful_task", "hidden_failure", "reread_after_compaction", "ineffective_compaction"]) {
      expect(rules).toContain(rule)
    }
    expect(report.hints).toContainEqual(expect.objectContaining({ rule: "check_regression_after_compaction", compactionId: trace.compact }))
    expect(report.checks.map((c: { result: string }) => c.result)).toEqual(["passed", "passed", "passed", "failed"])
    expect(report.children).toMatchObject({ total: 1, done: 1 })
    expect(report.delegations).toContainEqual(expect.objectContaining({ operation: "rlm.collect", ok: true }))
    expect(skills).toHaveLength(1)
    const draft = skills[0]
    expect(draft.examples).toBe(2)
    expect(draft.markdown).toStartWith("---\nname: trace-typescript-inspect-edit-collect-bun-test\n")
    expect(draft.markdown).toContain("Evals")
    expect(draft.markdown).toContain(report.sessionRef)
    expect(draft.markdown).not.toContain("bun test")
    expect((await run()).out).toContain(draft.markdown)
    expect((await run("--install", "../escape")).code).not.toBe(0)
    trace.turn(0)
    expect((await run("--install", draft.reviewId)).err).toContain("stale")
    expect(existsSync(project)).toBeFalse()
    const next = JSON.parse((await run("--json")).out).skills[0]
    const args = ["--install", next.reviewId]
    const other = join(root, "elsewhere")
    mkdirSync(other)
    symlinkSync(other, project)
    expect((await run(...args)).code).not.toBe(0)
    expect(readdirSync(other)).toEqual([])
    rmSync(project)
    expect((await run(...args)).code).toBe(0)
    const file = join(project, "skills", next.name, "SKILL.md")
    expect(readFileSync(file, "utf8")).toBe(next.markdown)
    writeFileSync(file, "edited by user")
    expect((await run(...args)).err).toContain("overwrite")
    expect(readFileSync(file, "utf8")).toBe("edited by user")
    expect(existsSync(join(home, "skills"))).toBeFalse()
  } finally {
    if (daemon.listening) await new Promise<void>(resolve => daemon.close(() => resolve()))
    rmSync(root, { recursive: true, force: true })
  }
}, 20_000)
