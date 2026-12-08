import { expect, test } from "bun:test"
import { execFileSync } from "node:child_process"
import { mkdtempSync, mkdirSync, writeFileSync, realpathSync, rmSync } from "node:fs"
import { createServer, type Socket } from "node:net"
import { join } from "node:path"
import { tmpdir } from "node:os"
import { cliBinary } from "./helpers/cli"

test("native diff and isolated worktree use the selected repository", () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "pylon-workspace-")))
  const cwd = join(root, "project")
  mkdirSync(cwd)
  const git = (...args: string[]) => execFileSync("git", args, { cwd, encoding: "utf8" })
  function diff(...args: string[]) {
    const result = Bun.spawnSync([cliBinary, "--cwd", cwd, ...args, "diff", "--json"], {
      cwd: root, env: { ...process.env, PYLON_HOME: join(root, "home") }, stdout: "pipe", stderr: "pipe",
    })
    expect(result.stderr.toString()).toBe("")
    expect(result.exitCode).toBe(0)
    return JSON.parse(result.stdout.toString()).diff as string
  }
  try {
    git("init", "-q")
    writeFileSync(join(cwd, ".gitignore"), "ignored\n")
    writeFileSync(join(cwd, "tracked.txt"), "base\n")
    git("add", ".")
    expect(diff()).toContain("+base")
    git("-c", "user.name=test", "-c", "user.email=test@example.invalid", "commit", "-qm", "base")
    writeFileSync(join(cwd, "tracked.txt"), "staged\n")
    git("add", "tracked.txt")
    // Restoring HEAD leaves two real changes on opposite sides of the index.
    writeFileSync(join(cwd, "tracked.txt"), "base\n")
    writeFileSync(join(cwd, "new file.md"), "你好\n")
    writeFileSync(join(cwd, "ignored"), "ignored payload")
    const patch = diff()
    expect(patch).toContain("+staged")
    expect(patch).toContain("Unstaged changes")
    expect(patch).toContain("-staged")
    expect(patch).toContain("+你好")
    expect(patch).not.toContain("ignored payload")
    expect(diff("--worktree", "fix")).toBe("")
    const worktrees = git("worktree", "list", "--porcelain")
    expect(worktrees).toContain("branch refs/heads/pylon/fix")
    expect(diff("--worktree", "fix")).toBe("")
    expect(git("worktree", "list", "--porcelain")).toBe(worktrees)
    expect(git("status", "--short")).toContain("tracked.txt")
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})

// Exercise parsing at the public process/protocol boundary, not a test copy of the parser.
async function withTaskPeer(run: (cli: (...args: string[]) => Promise<{ code: number; err: string }>, sent: unknown[]) => Promise<void>) {
  const root = mkdtempSync("/tmp/pylon-task-cli-")
  const socket = join(root, "daemon.sock")
  const sent: unknown[] = []
  const connections = new Set<Socket>()
  const server = createServer(conn => {
    connections.add(conn)
    conn.on("close", () => connections.delete(conn))
    let buffer = ""
    conn.on("data", data => {
      buffer += data
      while (buffer.includes("\n")) {
        const end = buffer.indexOf("\n")
        const frame = JSON.parse(buffer.slice(0, end)) as { type: string; payload: unknown }
        buffer = buffer.slice(end + 1)
        let type: string, payload: unknown, seq = 0
        if (frame.type === "workspace.select") {
          type = "workspace.selected"; payload = { path: root }
        } else if (frame.type === "session.attach") {
          type = "session.snapshot"; payload = { session_id: "fixture", workspace: root }
        } else {
          sent.push([frame.type, frame.payload])
          type = "long_tasks.state"; payload = { goal: null, schedules: [] }; seq = 1
        }
        conn.write(JSON.stringify({ type, seq, payload }) + "\n")
      }
    })
  })
  await new Promise<void>(ready => server.listen(socket, ready))
  try {
    await run(async (...args) => {
      const child = Bun.spawn([cliBinary, ...args], {
        cwd: root, env: { ...process.env, PYLON_HOME: root, PYLON_SOCK: socket },
        stdin: "ignore", stdout: "pipe", stderr: "pipe", timeout: 5000,
      })
      const [code, , err] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()])
      return { code, err }
    }, sent)
  } finally {
    for (const conn of connections) conn.destroy()
    await new Promise<void>(done => server.close(() => done()))
    rmSync(root, { recursive: true, force: true })
  }
}

test("native budget and heartbeat CLI forms map to the durable task protocol", async () => {
  await withTaskPeer(async (cli, sent) => {
    for (const args of [
      ["goal", "fixture", "--turns", "3", "--seconds", "120", "写一个例子"],
      ["heartbeat", "fixture", "5m", "检查进度"],
      ["schedule", "add", "fixture", "cron", "30 9 * * MON-FRI", "检查昨天的结果"],
      ["schedule", "pause", "fixture", "daily"],
      ["schedule", "resume", "fixture", "daily"],
      ["goal", "fixture", "check --gate-timeout help --gate printf '%s' pass"],
    ]) expect(await cli(...args)).toEqual({ code: 0, err: "" })
    expect(sent).toEqual([
      ["goal.set", { objective: "写一个例子", max_turns: 3, max_seconds: 120 }],
      ["schedule.add", { every_seconds: 300, prompt: "检查进度" }],
      ["schedule.add", { cron: "30 9 * * MON-FRI", prompt: "检查昨天的结果" }],
      ["schedule.pause", { id: "daily" }],
      ["schedule.resume", { id: "daily" }],
      ["goal.set", { objective: "check --gate-timeout help", gate: "printf '%s' pass" }],
    ])
    expect((await cli("goal", "fixture", "--tokens", "0", "test")).code).toBe(1)
    expect(sent).toHaveLength(6)
  })
})

test("native loop recognizes leading intervals first, then trailing every clauses, and preserves other prompts", async () => {
  await withTaskPeer(async (cli, sent) => {
    for (const input of ["5m check every 2 hours", "check CI every 2 hours", "check CI every 30s", "check every PR", "5m", "", "status"]) {
      expect(await cli("loop", "fixture", input)).toEqual({ code: 0, err: "" })
    }
    expect(sent).toEqual([
      ["loop.add", { every_seconds: 300, prompt: "check every 2 hours" }],
      ["loop.add", { every_seconds: 7200, prompt: "check CI" }],
      ["loop.add", { every_seconds: 30, prompt: "check CI" }],
      ["loop.add", { prompt: "check every PR" }],
      ["loop.add", { every_seconds: 300, prompt: "" }],
      ["loop.add", { prompt: "" }],
      ["loop.add", { prompt: "status" }],
    ])
    const invalid = await cli("loop", "fixture", "0m test")
    expect(invalid.code).toBe(1)
    expect(invalid.err).toContain("positive")
    expect(sent).toHaveLength(7)
  })
})
