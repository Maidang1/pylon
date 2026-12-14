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

test("diff --json returns a UTF-8 prefix of a patch larger than 8 MiB", () => {
  const cwd = mkdtempSync(join(tmpdir(), "pylon-large-diff-"))
  const git = (...args: string[]) => execFileSync("git", args, { cwd, encoding: "utf8" })
  const path = join(cwd, "large.txt")
  try {
    git("init", "-q")
    writeFileSync(path, "seed\n")
    git("add", "large.txt")
    const seedPatch = "Staged changes\n" + git("diff", "--cached", "--no-color")
    const headerBytes = Buffer.byteLength(seedPatch.slice(0, seedPatch.lastIndexOf("+seed") + 1))
    const limit = 2 * 1024 * 1024
    // Leave one byte for a three-byte character at the capture boundary.
    const padding = "x".repeat(limit - headerBytes - 1)
    writeFileSync(path, padding + "猫".repeat(3 * 1024 * 1024) + "\n")
    git("add", "large.txt")
    const result = Bun.spawnSync([cliBinary, "--cwd", cwd, "diff", "--json"], {
      cwd, env: { ...process.env, PYLON_HOME: join(cwd, ".git", "home") },
      stdout: "pipe", stderr: "pipe", maxBuffer: limit + 8192,
    })
    expect(result.stderr.toString()).toBe("")
    expect(result.exitCode).toBe(0)
    const patch: string = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(result.stdout)).diff
    const marker = "\n[diff truncated at 2 MiB]\n"
    expect(patch.endsWith("x" + marker)).toBe(true)
    expect(Buffer.byteLength(patch)).toBe(limit - 1 + marker.length)
  } finally {
    rmSync(cwd, { recursive: true, force: true })
  }
})

// Exercise parsing at the public process/protocol boundary, not a test copy of the parser.
async function withTaskPeer(run: (cli: (...args: string[]) => Promise<{ code: number; err: string; out: string }>, sent: unknown[], received: string[]) => Promise<void>, legacy = false) {
  const root = mkdtempSync("/tmp/pylon-task-cli-")
  const socket = join(root, "daemon.sock")
  const sent: unknown[] = []
  const received: string[] = []
  const capabilities = legacy ? {} : { long_tasks_result: true }
  const connections = new Set<Socket>()
  const server = createServer(conn => {
    connections.add(conn)
    conn.on("close", () => connections.delete(conn))
    let buffer = ""
    conn.on("data", data => {
      buffer += data
      while (buffer.includes("\n")) {
        const end = buffer.indexOf("\n")
        const frame = JSON.parse(buffer.slice(0, end)) as { type: string; payload: Record<string, unknown> }
        received.push(frame.type)
        buffer = buffer.slice(end + 1)
        let type: string, payload: unknown, seq = 0
        if (frame.type === "workspace.select") {
          type = "workspace.selected"; payload = { path: root, ...capabilities }
        } else if (frame.type === "session.attach" || frame.type === "session.create") {
          type = "session.snapshot"; payload = { session_id: "fixture", workspace: root, ...capabilities }
        } else {
          const { request_id, ...args } = frame.payload
          sent.push([frame.type, args])
          const stale = { goal: { objective: args.objective ?? "stale" }, schedules: [] }
          if (legacy) {
            conn.write(JSON.stringify({ type: "long_tasks.state", seq: 1, payload: stale }) + "\n")
            continue
          }
          for (const event of [
            { type: "long_tasks.state", seq: 0, payload: stale },
            { type: "long_tasks.state", seq: 2, payload: stale },
            { type: "error", seq: 0, payload: { message: "attachment warning" } },
            { type: "long_tasks.result", seq: 0, payload: { request_id: "another-request", state: stale } },
            { type: "long_tasks.result", seq: 3, payload: { request_id, state: stale } },
          ]) conn.write(JSON.stringify(event) + "\n")
          type = "long_tasks.result"
          payload = args.objective === "reject goal"
            ? { request_id, error: "GoalAlreadyActive" }
            : { request_id, state: { goal: null, schedules: [] } }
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
      const [code, out, err] = await Promise.all([child.exited, new Response(child.stdout).text(), new Response(child.stderr).text()])
      return { code, out, err }
    }, sent, received)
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
      ["heartbeat", "--follow-up", "fixture", "--every", "2m", "--", "print", "--help"],
      ["heartbeat", "fixture", "--steer", "check CI"],
      ["schedule", "add", "fixture", "cron", "30 9 * * MON-FRI", "检查昨天的结果"],
      ["schedule", "pause", "fixture", "daily"],
      ["schedule", "resume", "fixture", "daily"],
      ["goal", "fixture", "check --gate-timeout help --gate printf '%s' pass"],
    ]) expect(await cli(...args)).toMatchObject({ code: 0, err: "" })
    expect(sent).toEqual([
      ["goal.set", { objective: "写一个例子", max_turns: 3, max_seconds: 120 }],
      ["schedule.add", { every_seconds: 300, prompt: "检查进度", delivery_mode: "steer" }],
      ["schedule.add", { every_seconds: 120, prompt: "print --help", delivery_mode: "follow_up" }],
      ["schedule.add", { every_seconds: 300, prompt: "check CI", delivery_mode: "steer" }],
      ["schedule.add", { cron: "30 9 * * MON-FRI", prompt: "检查昨天的结果" }],
      ["schedule.pause", { id: "daily" }],
      ["schedule.resume", { id: "daily" }],
      ["goal.set", { objective: "check --gate-timeout help", gate: "printf '%s' pass" }],
    ])
    expect((await cli("goal", "fixture", "--tokens", "0", "test")).code).toBe(1)
    expect(sent).toHaveLength(8)
  })
})

test("native loop recognizes leading intervals first, then trailing every clauses, and preserves other prompts", async () => {
  await withTaskPeer(async (cli, sent) => {
    for (const input of ["5m check every 2 hours", "check CI every 2 hours", "check CI every 30s", "check every PR", "5m", "", "status"]) {
      expect(await cli("loop", "fixture", input)).toMatchObject({ code: 0, err: "" })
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

test("task CLI waits for its own state or error across racing snapshots and results", async () => {
  await withTaskPeer(async (cli, sent) => {
    for (const args of [
      ["schedule", "--json", "add", "fixture", "every", "5m", "--", "--help"],
      ["schedule", "list", "fixture", "--json"],
    ]) {
      const { code, out, err } = await cli(...args)
      expect({ code, err }).toEqual({ code: 0, err: "" })
      expect(JSON.parse(out)).toEqual({ goal: null, schedules: [] })
    }
    const failed = await cli("--goal", "reject goal")
    expect(failed.code).toBe(1)
    expect(failed.err).toContain("GoalAlreadyActive")
    expect(sent).toEqual([
      ["schedule.add", { every_seconds: 300, prompt: "--help" }],
      ["long_tasks.get", {}],
      ["goal.set", { objective: "reject goal" }],
    ])
  })
})

test("task CLI on a legacy daemon requests a restart before sending tasks or creating a goal session", async () => {
  await withTaskPeer(async (cli, sent, received) => {
    for (const args of [
      ["schedule", "add", "fixture", "every", "5m", "--", "--help"],
      ["goal", "fixture", "pause"],
      ["schedule", "list", "fixture"],
      ["--goal", "new session"],
    ]) {
      const { code, out, err } = await cli(...args)
      expect(code).toBe(1)
      expect(out).toBe("")
      expect(err).toContain("pylon-agent daemon restart")
    }
    expect(sent).toEqual([])
    expect(received).toEqual([
      "workspace.select", "session.attach",
      "workspace.select", "session.attach",
      "workspace.select", "session.attach",
      "workspace.select",
    ])
  }, true)
})
