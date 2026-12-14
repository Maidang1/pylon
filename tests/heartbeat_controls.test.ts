import { expect, test } from "bun:test"
import { withSessionDaemon } from "./fixtures/session-daemon"
import { editor } from "./helpers/prompt-terminal"

test("Prime cron requires both day fields while existing schedules keep Unix matching", async () => {
  await withSessionDaemon(async f => {
    await f.snapshot("session.create", { session_id: "cron-rules" })
    const cron = "0 0 1-7 * 5"
    const add = (prime_cron: boolean) => f.request("schedule.add", {
      request_id: String(prime_cron), prompt: "calendar", cron, prime_cron,
    }, "long_tasks.result")
    await add(false)
    const [unix, prime] = (await add(true)).payload.state.schedules
    expect(new Date(prime.next_at_ms).getUTCDate()).toBeLessThanOrEqual(7)
    expect(new Date(prime.next_at_ms).getUTCDay()).toBe(5)
    expect(unix.next_at_ms).toBeLessThanOrEqual(prime.next_at_ms)
    expect(unix.next_at_ms - Date.now()).toBeLessThanOrEqual(7 * 86_400_000)
  })
})

test("cron heartbeat survives restart and resumes on the next UTC boundary without replacing unrelated schedules", async () => {
  await withSessionDaemon(async f => {
    const session_id = "calendar-control"
    await f.snapshot("session.create", { session_id })
    let seq = 0
    const request = async (cmd: string, fields: Record<string, unknown>) =>
      (await f.request(cmd, { ...fields, request_id: String(++seq) }, "long_tasks.result")).payload
    const add = (cron: string) => request("schedule.add", {
      prompt: "weekly build", cron, current_heartbeat: true, delivery_mode: "follow_up",
    })
    await request("schedule.add", { prompt: "ordinary", every_seconds: 3600 })
    const job = (await add("0 0 * * 1")).state.schedules[1]
    expect(job).toMatchObject({ status: "scheduled", every_seconds: null, delivery_mode: "follow_up" })
    expect((await add("60 99 * * *")).error).toBeTruthy()
    const paused = await request("schedule.heartbeat", { action: "pause" })
    expect(paused.state.schedules[1]).toMatchObject({ id: job.id, status: "paused", next_at_ms: null })
    await f.restart()
    await f.snapshot("session.attach", { session_id })
    const rows = (await f.request("heartbeat.list", {}, "heartbeat.list_result")).payload.heartbeats
    expect(rows).toHaveLength(1)
    expect(rows[0]).toMatchObject({ id: job.id, cron: "0 0 * * 1", status: "paused" })
    const resumed = await f.request("heartbeat.manage", { session_id, id: job.id, action: "resume" }, "heartbeat.list_result")
    const next = resumed.payload.heartbeats[0].next_at_ms
    expect(next).toBeGreaterThan(Date.now())
    expect(next % 86_400_000).toBe(0)
    expect(new Date(next).getUTCDay()).toBe(1)
    const stopped = await request("schedule.heartbeat", { action: "stop" })
    expect(stopped.state.schedules.map((s: { prompt: string }) => s.prompt)).toEqual(["ordinary"])
    expect(f.modelInputs).toHaveLength(0)
  })
}, 20_000)

test("terminal heartbeat status and calendar grammar keep instructions literal and reject short intervals", async () => {
  const t = await editor()
  const submit = (cmd: string) => { t.paste(cmd); t.key("\r") }
  try {
    submit("/heartbeat")
    await t.request("long_tasks.get")
    t.send("long_tasks.state", { schedules: [
      { id: "ordinary", status: "scheduled", every_seconds: 60, prompt: "other reminder" },
      { id: "h", current_heartbeat: true, delivery_mode: "steer", status: "paused", cron: "0 9 * * 1", prompt: "build review" },
    ] })
    await t.seen("Heartbeat · paused · Mondays 09:00 UTC (0 9 * * 1)")
    expect(t.frame()).not.toContain("other reminder")
    submit("/heartbeat pause")
    expect(await t.request("schedule.heartbeat")).toEqual({ action: "pause" })
    submit("/heartbeat --every=5s too frequent")
    await t.seen("at least 10 seconds")
    submit("/cron add 0 9 * * * extra -- bad")
    await t.seen("Use /cron")
    expect(t.count("schedule.add")).toBe(0)
    submit('/heartbeat --every="15 m" check  CI --deliver=follow-up')
    expect(await t.request("schedule.add")).toEqual({ every_seconds: 900, current_heartbeat: true, delivery_mode: "follow_up", prompt: "check  CI" })
    submit('/heartbeat --follow_up --every "0 9 * * 1" -- keep --steer')
    expect(await t.request("schedule.add", 2)).toEqual({ cron: "0 9 * * 1", current_heartbeat: true, delivery_mode: "follow_up", prompt: "keep --steer" })
    submit("/cron @daily -- 10:00 summary")
    expect(await t.request("schedule.add", 3)).toEqual({ cron: "0 0 * * *", prime_cron: true, prompt: "10:00 summary" })
    expect(t.count("prompt.submit")).toBe(0)
  } finally { await t.close() }
}, 20_000)

test("heartbeat detail selection follows the session and job across refresh", async () => {
  const t = await editor()
  try {
    t.paste("/heartbeats")
    t.key("\r")
    await t.request("heartbeat.list")
    const row = { id: "same", session_id: "one", title: "First", prompt: "review", status: "paused", delivery_mode: "follow_up", cron: "0 9 * * 1" }
    const other = { ...row, session_id: "other", title: "Second", status: "scheduled" }
    t.send("heartbeat.list_result", { heartbeats: [row, other] })
    await t.seen("Mondays 09:00 UTC")
    t.key("\x1b[C")
    await t.seen("Resume heartbeat")
    t.key("r")
    await t.request("heartbeat.list", 2)
    t.send("heartbeat.list_result", { heartbeats: [other, row] })
    t.key("\r")
    expect(await t.request("heartbeat.manage")).toEqual({ session_id: "one", id: "same", action: "resume" })
    t.send("heartbeat.list_result", { heartbeats: [other, { ...row, status: "scheduled" }] })
    await t.seen("Heartbeats · all sessions")
    t.key("\r")
    await t.seen("Pause heartbeat")
    t.key("\x1b[B\r")
    await t.seen("Stop this heartbeat?")
    t.key("y")
    expect(await t.request("heartbeat.manage", 2)).toEqual({ session_id: "one", id: "same", action: "stop" })
  } finally { await t.close() }
}, 20_000)

test("the current heartbeat replaces only its own setting and the catalog can control an agent heartbeat", async () => {
  await withSessionDaemon(async f => {
    const session_id = "heartbeat-controls"
    await f.snapshot("session.create", { session_id })
    let seq = 0
    const request = async (cmd: string, data: Record<string, unknown>) => {
      const reply = await f.request(cmd, { ...data, request_id: String(++seq) }, "long_tasks.result")
      expect(reply.payload.error).toBeFalsy()
      return reply.payload.state.schedules as { id: string; prompt: string; status: string }[]
    }
    const current = (prompt: string) => request("schedule.add", {
      prompt, delivery_mode: "steer", every_seconds: 600, current_heartbeat: true,
    })
    await request("schedule.add", { prompt: "regular", every_seconds: 120 })
    await request("schedule.add", { prompt: "independent", every_seconds: 600, delivery_mode: "follow_up" })
    await current("old task")
    const jobs = await current("replacement")
    expect(jobs.map(j => j.prompt)).toEqual(["regular", "independent", "replacement"])
    const paused = await request("schedule.heartbeat", { action: "pause" })
    expect(paused.map(j => j.status)).toEqual(["scheduled", "scheduled", "paused"])
    await f.restart()
    await f.snapshot("session.attach", { session_id })
    const resumed = await request("schedule.heartbeat", { action: "resume" })
    expect(resumed.at(-1)).toMatchObject({ id: jobs.at(-1)!.id, status: "scheduled" })
    const cell = async (code: string) => {
      const [, done] = await Promise.all([f.waitForIdle(), f.request("prompt.submit", { text: "!" + code }, "ptc.exec_end")])
      expect(done.payload.error || done.payload.ok).toBe(true)
      return String(done.payload.stdout).trim()
    }
    const id = await cell('print((await rlm_heartbeat.create("read CI", interval="15m", label="ci"))["heartbeat"]["id"])')
    const catalog = async (action?: string) => {
      const res = await f.request(action ? "heartbeat.manage" : "heartbeat.list",
        action ? { session_id, id, action } : {}, "heartbeat.list_result")
      return res.payload.heartbeats as { id: string; status: string; agent_owned: boolean }[]
    }
    expect((await catalog()).find(r => r.id === id)).toMatchObject({ agent_owned: true, label: "ci", status: "scheduled" })
    expect((await catalog("pause")).find(r => r.id === id)?.status).toBe("paused")
    await cell('assert (await rlm_heartbeat.list())["heartbeats"][0]["status"] == "paused"')
    expect((await catalog("resume")).find(r => r.id === id)?.status).toBe("scheduled")
    const remaining = await request("schedule.heartbeat", { action: "stop" })
    expect(remaining.map(r => r.prompt)).toEqual(["regular", "independent", "read CI"])
    expect((await catalog("stop")).map(r => r.id)).toEqual([jobs[1]!.id])
    await cell('assert (await rlm_heartbeat.list(include_inactive=True))["heartbeats"][0]["status"] == "cancelled"')
  })
}, 40_000)
