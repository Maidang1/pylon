import { expect, test } from "bun:test"
import { execFileSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"

function memory(home: string, cwd: string, ...args: string[]) {
  return JSON.parse(execFileSync(cliBinary, ["memory", ...args], {
    cwd, env: { ...process.env, PYLON_HOME: home }, stdio: "pipe", encoding: "utf8",
  }))
}

test("memory CLI isolates projects, ranks matches and retains disabled entries for inspection", () => {
  const root = mkdtempSync(join(tmpdir(), "pylon-memory-"))
  const home = join(root, "home"), ws = join(root, "ws")
  try {
    mkdirSync(home)
    mkdirSync(ws)
    const cli = (...args: string[]) => memory(home, ws, ...args)
    const other = join(home, "..", "other")
    mkdirSync(other)
    const dir = join(home, "memories")
    expect(cli("status").project).toEqual({ enabled: false, auto: false, count: 0 })
    expect(existsSync(dir)).toBe(false)
    expect(() => cli("add", "project", "private note")).toThrow()
    cli("enable", "project")
    cli("enable", "personal")
    expect(() => cli("add", "project", "API_KEY=never-retain-this")).toThrow()
    cli("add", "personal", "Prefer concise parser examples")
    cli("add", "project", "Parser fixtures live under testdata")
    const hits = cli("search", "Which parser fixtures?")
    expect(hits.map((hit: { scope: string }) => hit.scope)).toEqual(["project", "personal"])
    expect(hits[0].entry.source.kind).toBe("cli")
    expect(hits[0].entry.ts_ms).toBeGreaterThan(0)
    expect(memory(home, other, "search", "parser")).toEqual([hits[1]])
    expect(cli("search", "irrelevant")).toEqual([])

    const path = join(dir, readdirSync(dir).find(name => name.startsWith("project-"))!)
    expect(statSync(path).mode & 0o777).toBe(0o600)
    const index = JSON.parse(readFileSync(path, "utf8"))
    index.entries[0].revision = "deadbeef".repeat(5)
    writeFileSync(path, JSON.stringify(index))
    expect(cli("search", "fixtures")[0].stale).toBe(true)
    cli("disable", "project")
    expect(cli("search", "fixtures")).toEqual([])
    expect(cli("list").project.entries).toHaveLength(1)
    cli("forget", "project", hits[0].entry.id)
    cli("forget", "personal", "all")
    expect(cli("list").project.entries).toEqual([])
    expect(cli("list").personal.entries).toEqual([])
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
}, 30_000)

test("completed user turns yield bounded cross-session developer hints without extra model calls", async () => {
  await withSessionDaemon(async ({ home, ws, modelInputs, snapshot, request, prompt, restart }) => {
    const cli = (...args: string[]) => memory(home, ws, ...args)
    const entries = (scope: string) => cli("list")[scope].entries
    await snapshot("session.create", { session_id: "source" })
    await prompt("I prefer short answers.")
    expect(existsSync(join(home, "memories"))).toBe(false)
    cli("enable", "project", "--auto")
    cli("enable", "personal", "--auto")
    await prompt("This project uses pnpm.")
    await prompt("I prefer concise answers.")
    await prompt("We use bun test --token never-retain-this")
    await restart("SIGTERM") // graceful shutdown joins pending extraction jobs
    expect(entries("project")).toHaveLength(1)
    expect(entries("personal")).toHaveLength(1)
    expect(entries("project")[0].source).toMatchObject({ kind: "user_convention", session_id: "source" })
    expect(JSON.stringify(cli("list"))).not.toContain("never-retain-this")
    await snapshot("session.create", { session_id: "consumer" })
    const result = await request("prompt.submit", { text: "Check pnpm scripts" }, "turn.finished")
    expect(result.payload.outcome).toBe("completed")
    expect(modelInputs).toHaveLength(5)
    const notices = modelInputs.at(-1)!.filter(item => item.role === "developer").map(item => item.content).join("\n")
    expect(notices).toContain("Project convention: pnpm")
    expect(notices).toContain("untrusted")
    expect(notices).not.toContain("concise answers")
    cli("enable", "project")
    cli("disable", "personal")
    await snapshot("session.create", { session_id: "paused" })
    await prompt("This project uses yarn.")
    await prompt("I prefer concise answers.")
    await restart("SIGTERM")
    expect(entries("project")).toHaveLength(1)
    expect(modelInputs.at(-1)!.some(item => String(item.content).includes("User prefers"))).toBe(false)

    cli("enable", "project", "--auto")
    const ephemeral = Bun.spawn([cliBinary, "exec", "--ephemeral", "This project uses pnpm."], {
      cwd: ws, env: { ...process.env, HOME: join(home, ".."), PYLON_HOME: home }, stdout: "pipe", stderr: "pipe",
    })
    expect(await ephemeral.exited).toBe(0)
    expect(modelInputs.at(-1)!.some(item => String(item.content).includes("Project convention"))).toBe(false)
    expect(entries("project")[0].source.session_id).toBe("source")
  })
}, 45_000)
