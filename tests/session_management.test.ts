import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { cliBinary } from "./helpers/cli"

type Fixture = Parameters<Parameters<typeof withSessionDaemon>[0]>[0]

function client(f: Fixture) {
  function run(...args: string[]) {
    const proc = Bun.spawnSync([cliBinary, ...args], {
      cwd: f.ws, env: { ...process.env, PYLON_HOME: f.home, PYLON_SOCK: join(f.home, "../daemon.sock") },
    })
    return { code: proc.exitCode, stdout: proc.stdout.toString(), stderr: proc.stderr.toString() }
  }
  function json(...args: string[]) {
    const output = run(...args)
    expect(output.stderr || output.code).toBe(0)
    return JSON.parse(output.stdout)
  }
  async function create(session_id: string, title: string) {
    await f.snapshot("session.create", { session_id })
    await f.request("session.rename", { title }, "session.renamed")
  }
  return { run, json, create }
}

test("agents distinguish active and saved roots, with ID, unique name and ambiguous selector handling", async () => {
  await withSessionDaemon(async f => {
    const { create, json, run } = client(f)
    await create("catalog-1-face", "Review desk")
    await create("catalog-2", "Same name")
    await create("catalog-3", "Same name")
    await f.restart()
    expect(json("list", "--json")).toEqual([])
    const saved = json("list", "-a", "--json")
    expect(saved).toHaveLength(3)
    expect(saved).toContainEqual(expect.objectContaining({ id: "catalog-1-face", source: "saved", loaded: false, status: "inactive" }))
    expect(json("session", "list", "--json")).toHaveLength(3)
    expect(json("agents", "--json")).toEqual([])
    expect(run("rename", "Same name", "unwanted").stderr).toContain("Ambiguous session")
    expect(run("stop", "catalog-").stderr).toContain("Ambiguous session")
    expect(json("status", "Review desk", "--json")).toMatchObject({ session_id: "catalog-1-face", title: "Review desk" })
    expect(json("agents", "--json")).toEqual([expect.objectContaining({ id: "catalog-1-face", source: "active", loaded: true, status: "idle" })])
    expect(json("rename", "face", "Review", "owner", "--json")).toMatchObject({ session_id: "catalog-1-face", title: "Review owner" })
    expect(json("stop", "Review owner", "--json")).toMatchObject({ session_id: "catalog-1-face", was_busy: false })
    expect((await f.snapshot("session.attach", { session_id: "Review owner" })).payload.session_id).toBe("catalog-1-face")
    expect(json("sessions", "--all", "--json")).toHaveLength(3)
    expect(run("status", "Review desk").stderr).toContain("Unknown session")
  })
}, 30_000)

test("schedule accepts named owners, aliases, raw cron, long units and detached global cancellation", async () => {
  await withSessionDaemon(async f => {
    const { create, json, run } = client(f)
    await create("sched-alpha", "Alpha Team")
    await create("sched-beta", "Beta")
    const add = (name: string, ...args: string[]) => json("schedule", "add", "--json", name, ...args)
    const first = add("Alpha Team", "each", "30", "minutes", "--", "go", "--json").job
    expect(first).toMatchObject({ session_id: "sched-alpha", every_seconds: 1800, prompt: "go --json" })
    const second = add("Beta", "@weekly", "--", "weekly").job
    expect(second).toMatchObject({ cron: "0 0 * * 0", timezone: "UTC" })
    const third = add("Alpha Team", "15", "9", "*", "*", "MON-FRI", "--", "weekday").job
    expect(third).toMatchObject({ cron: "15 9 * * MON-FRI", prompt: "weekday" })
    expect(run("schedule", "add", "Beta", "each 5s", "--", "too fast").stderr).toContain("at least 10 seconds")
    expect(run("schedule", "add", "Beta", "0 0 * * * bogus", "--", "invalid").code).toBe(1)
    json("schedule", "--json", "pause", "Alpha Team", first.id)
    const scoped = json("schedule", "list", "Alpha Team", "--json").jobs
    expect(scoped).toHaveLength(2)
    expect(scoped[0].id).toBe(third.id)
    expect(scoped[1]).toMatchObject({ id: first.id, status: "paused", next_at_ms: null, session_id: "sched-alpha" })
    const owner = (await f.snapshot("session.attach", { session_id: "sched-beta" })).payload.session_id
    expect((await f.request("schedule.list", {}, "schedule.list_result")).payload.jobs).toHaveLength(3)
    expect((await f.request("session.rename", { title: "Other" }, "session.renamed")).session_id).toBe(owner)
    const cancelled = json("schedule", "cancel", second.id, "--json")
    expect(cancelled.job).toMatchObject({ id: second.id, status: "cancelled", session_id: "sched-beta" })
    await f.restart("SIGKILL")
    expect(json("schedule", "list", "--json").jobs).toHaveLength(2)
    expect(json("schedule", "list", "--all", "Other", "--json").jobs).toEqual([expect.objectContaining({ id: second.id, status: "cancelled", next_at_ms: null })])
    expect(json("schedule", "--json", "list", "-a").jobs).toHaveLength(3)
    expect(run("schedule", "cancel", second.id).stderr).toContain("UnknownSchedule")
    expect(run("schedule", "list").stdout).toContain("Alpha Team")
  })
}, 35_000)

test("schedule cancel refuses duplicate IDs before writing and a scoped cancel changes only its owner", async () => {
  await withSessionDaemon(async f => {
    const { create, json, run } = client(f)
    const file = (root: string) => join(f.home, "session-artifacts", root, "long-tasks.json")
    for (const id of ["left", "right"]) {
      await create(id, id)
      await f.request("schedule.add", { every_seconds: 3600, prompt: id, request_id: id }, "long_tasks.result")
      const data = JSON.parse(readFileSync(file(id), "utf8"))
      data.schedules[0].id = "0123456789abcdef"
      writeFileSync(file(id), JSON.stringify(data))
    }
    await f.restart()
    const job = "0123456789abcdef"
    const ambiguous = run("schedule", "cancel", job)
    expect(ambiguous.code).toBe(1)
    expect(ambiguous.stderr).toContain("AmbiguousSchedule")
    expect(json("schedule", "list", "--json").jobs).toHaveLength(2)
    expect(json("schedule", "cancel", "left", job, "--json").job.session_id).toBe("left")
    expect(json("schedule", "list", "--json").jobs).toEqual([expect.objectContaining({ id: job, session_id: "right", status: "scheduled" })])
    expect(json("schedule", "cancel", job, "--json").job.session_id).toBe("right")
    expect(json("schedule", "list", "--json").jobs).toEqual([])
  })
}, 30_000)

test("a detached one-shot records a real run and only remains in history after completion", async () => {
  await withSessionDaemon(async f => {
    const { create, json, run } = client(f)
    expect(json("schedule", "list", "--json").jobs).toEqual([])
    expect(run("schedule", "list", "latest").code).toBe(1)
    expect(json("list", "-a", "--json")).toEqual([])
    await create("scheduled-once", "Run once")
    const job = json("schedule", "--json", "add", "Run once", "in", "1s", "--", "one-shot check").job
    const deadline = Date.now() + 15_000
    let done
    do {
      await Bun.sleep(100)
      const reply = await f.request("schedule.list", { include_inactive: true }, "schedule.list_result")
      done = reply.payload.jobs[0]
    } while (done?.status !== "completed" && Date.now() < deadline)
    expect(done).toMatchObject({ id: job.id, status: "completed", next_at_ms: null, run_count: 1 })
    expect(done.last_run_at_ms).toBeGreaterThanOrEqual(job.next_at_ms)
    expect(JSON.stringify(f.modelInputs)).toContain("one-shot check")
    expect(json("schedule", "list", "--json").jobs).toEqual([])
    await f.restart()
    expect(json("schedule", "list", "--all", "--json").jobs).toEqual([done])
  })
}, 30_000)
