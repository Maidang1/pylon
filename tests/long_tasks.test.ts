import { expect, test } from "bun:test"
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join, resolve } from "node:path"
import { DaemonClient } from "./helpers/daemon-client"
import { longTasks, type LongTasksState } from "./helpers/long-tasks"

const root = resolve(import.meta.dir, "..")
const session = "long-tasks-test"
const ok = { type: "response.completed", response: { usage: { input_tokens: 8, output_tokens: 3 } } }
const delta = (text: string) => ({ type: "response.output_text.delta", delta: text })
type Reply = (prompt: string, attempt: number) => unknown[] | Promise<unknown[]> | "hold"

async function fixture(reply: Reply) {
  const dir = mkdtempSync(join(tmpdir(), "pylon-long-"))
  const home = join(dir, "home")
  const workspace = join(dir, "workspace")
  const socketPath = join(dir, "sock")
  mkdirSync(home)
  mkdirSync(workspace)
  const prompts: string[] = []
  const inputs: Array<{ role?: string; content?: string }[]> = []
  const mock = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(req) {
      const data = await req.json() as { input: { content?: string }[] }
      const prompt = data.input.at(-1)?.content ?? ""
      prompts.push(prompt)
      inputs.push(data.input)
      const events = await reply(prompt, prompts.length)
      const body = events === "hold" ? new ReadableStream({
        start(controller) { controller.enqueue(new TextEncoder().encode('data: {"type":"response.output_text.delta","delta":"waiting"}\n\n')) },
      }) : [...events, ok].map(event => "data: " + JSON.stringify(event) + "\n\n").join("")
      return new Response(body, { headers: { "content-type": "text/event-stream" } })
    },
  })
  writeFileSync(join(home, "config.json"), JSON.stringify({ api_key: "local-test", base_url: mock.url.href + "v1", model: "fixture" }))
  const spawn = () => Bun.spawn([
    process.env.PYLON_DAEMON_BIN ?? join(root, "zig/zig-out/bin/pylond"), "--socket", socketPath, "--home", home, "--workspace", workspace,
    "--python-script", join(root, "python/ptc_worker/runtime.py"),
  ], { env: { ...process.env, HOME: dir }, stdout: "ignore", stderr: "inherit" })
  const statePath = join(home, "session-artifacts", session, "long-tasks.json")
  let proc = spawn()
  const connect = () => new DaemonClient({ autoSpawn: false, workspace, socketPath, homeDir: home })
  let client = connect()
  const state = (match: (s: LongTasksState) => boolean) =>
    client.waitForEvent<LongTasksState>(ev => ev.type === "long_tasks.state" && ev.session_id === session && match(ev.payload as LongTasksState))
      .then(ev => ev.payload)
  async function attach(create: boolean) {
    await client.connect()
    const result = state(() => true)
    if (create) client.createSession("Task test", session)
    else client.attachSession(session)
    return await result
  }
  const stop = async () => {
    client.close()
    proc.kill("SIGKILL")
    await proc.exited
  }
  async function close() {
    await stop()
    await mock.stop(true)
    rmSync(dir, { recursive: true, force: true })
  }
  try { await attach(true) } catch (err) { await close(); throw err }
  return {
    state, prompts, inputs, workspace, attach, close,
    get client() { return client },
    get api() { return longTasks(client) },
    async restartDetached(whileStopped?: (statePath: string) => void) {
      await stop()
      whileStopped?.(statePath)
      proc = spawn()
      client = connect()
    },
    persisted: () => JSON.parse(readFileSync(statePath, "utf8")) as LongTasksState,
  }
}

test("a goal continues in the same session, completes explicitly, and budgets stop subsequent turns", async () => {
  const f = await fixture((_, n) => [delta(n === 2 ? "Verified.\n[GOAL_COMPLETE]" : "Work in progress")])
  try {
    const done = f.state(s => s.goal?.status === "completed")
    f.api.setGoal("Check both changes", { max_turns: 2 })
    expect((await done).goal).toMatchObject({ objective: "Check both changes", turns_used: 2, tokens_used: 22 })
    expect(f.prompts[1]).toContain("turn 2/2")
    const exhausted = f.state(s => s.goal?.status === "exhausted")
    f.api.resumeGoal({ max_turns: 1 })
    expect((await exhausted).goal).toMatchObject({ turns_used: 1, tokens_used: 11, reason: "Turn budget exhausted" })
    await f.restartDetached()
    expect((await f.attach(false)).goal).toMatchObject({ status: "exhausted", turns_used: 1, tokens_used: 11 })
    expect(f.prompts).toHaveLength(3)
  } finally { await f.close() }
}, 20000)

test("token exhaustion stops a tool loop before execution and another request", async () => {
  const call = { type: "function_call", id: "fc1", name: "python_repl", call_id: "c1", arguments: JSON.stringify({ code: "print('unused')" }) }
  const f = await fixture(() => [
    { type: "response.output_item.added", item: { ...call, arguments: "" } },
    { type: "response.output_item.done", item: call },
  ])
  try {
    const done = f.state(s => s.goal?.status === "exhausted")
    f.api.setGoal("Bound model usage", { max_tokens: 5 })
    expect((await done).goal).toMatchObject({ tokens_used: 11, turns_used: 1, reason: "Token budget exhausted" })
    expect(f.prompts).toHaveLength(1)
  } finally { await f.close() }
}, 10000)

test("Esc pauses a streaming goal, and a fresh time budget interrupts an in-flight request", async () => {
  const f = await fixture(() => "hold")
  try {
    let streaming = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.api.setGoal("Wait for an update")
    await streaming
    const paused = f.state(s => s.goal?.status === "paused")
    const idle = f.client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
    f.client.send("stream.interrupt")
    await Promise.all([paused, idle])
    streaming = f.client.waitForEvent(e => e.type === "llm.text_delta")
    const exhausted = f.state(s => s.goal?.status === "exhausted")
    f.api.resumeGoal({ max_seconds: 1 })
    await streaming
    expect((await exhausted).goal?.reason).toBe("Time budget exhausted")
    expect(f.prompts).toHaveLength(2)
  } finally { await f.close() }
}, 12000)

test("one-shot and recurring schedules survive restart and run while detached", async () => {
  const f = await fixture(() => [delta("Checked")])
  try {
    const once = f.state(s => s.schedules.length === 1)
    f.api.at(Date.now() + 600, "!scheduled text, always sent to model")
    expect((await once).schedules[0]?.every_seconds).toBeNull()
    const both = f.state(s => s.schedules.length === 2)
    f.api.every(1, "Recurring check")
    const id = (await both).schedules[1]!.id
    await f.restartDetached()
    await waitUntil(() => f.prompts.filter(x => x === "Recurring check").length >= 2)
    const restored = await f.attach(false)
    expect(restored.schedules[0]).toMatchObject({ status: "completed", next_at_ms: null, every_seconds: null })
    expect(f.prompts.filter(x => x.startsWith("!scheduled"))).toHaveLength(1)
    const removed = f.state(s => s.schedules.length === 1)
    f.api.remove(id)
    await removed
    const before = f.prompts.length
    await Bun.sleep(1300)
    expect(f.prompts).toHaveLength(before)
  } finally { await f.close() }
}, 15000)

async function waitUntil(match: () => boolean) {
  const deadline = Date.now() + 6500
  while (!match()) {
    if (Date.now() >= deadline) throw new Error("Timed out waiting for daemon work")
    await Bun.sleep(30)
  }
}

test("restart pauses an in-flight claim and preserves the objective without replaying it", async () => {
  const f = await fixture(() => "hold")
  try {
    const streaming = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.api.setGoal("Start a non-idempotent operation")
    await streaming
    await f.restartDetached()
    const restored = await f.attach(false)
    expect(restored.goal).toMatchObject({ status: "paused", turns_used: 1, objective: "Start a non-idempotent operation" })
    expect(f.prompts).toHaveLength(1)
  } finally { await f.close() }
}, 12000)

test("pause and immediate resume use fresh accounting; a blocked response stays paused", async () => {
  const f = await fixture((_, n) => n === 1 ? "hold" : [delta("Need the missing input.\n[GOAL_BLOCKED]")])
  try {
    const streaming = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.api.setGoal("Check the input")
    await streaming
    // Send both commands without waiting for the old worker to finish.
    const blocked = f.state(s => s.goal?.reason === "Model requested user input")
    f.api.pauseGoal()
    f.api.resumeGoal({ max_turns: 3 })
    expect((await blocked).goal).toMatchObject({ status: "paused", turns_used: 1, tokens_used: 11, max_turns: 3 })
    const complete = f.state(s => s.goal?.reason === "Completed by user")
    f.api.completeGoal()
    await complete
    const cleared = f.state(s => s.goal === null)
    f.api.clearGoal()
    await cleared
    expect(f.prompts).toHaveLength(2)
  } finally { await f.close() }
}, 12000)

test("a due schedule waits for foreground work; removing it during execution cancels that turn", async () => {
  const f = await fixture(() => "hold")
  try {
    const started = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.client.submitPrompt("Foreground")
    await started
    const queued = f.state(s => s.schedules[0]?.status === "scheduled")
    f.api.at(Date.now(), "Background")
    const id = (await queued).schedules[0]!.id
    await Bun.sleep(450)
    expect(f.prompts).toEqual(["Foreground"])
    const running = f.state(s => s.schedules[0]?.status === "running")
    f.client.send("stream.interrupt")
    await running
    await waitUntil(() => f.prompts.includes("Background"))
    const idle = f.client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
    const removed = f.state(s => s.schedules.length === 0)
    f.api.remove(id)
    await Promise.all([removed, idle])
    expect(f.persisted().schedules).toEqual([])
    expect(f.prompts).toEqual(["Foreground", "Background"])
  } finally { await f.close() }
}, 12000)

test("invalid budgets and ambiguous schedules do not change durable state", async () => {
  const f = await fixture(() => [delta("unused")])
  try {
    for (const [command, payload] of [
      ["schedule.add", { prompt: "bad", every_seconds: 5, at_ms: Date.now() }],
      ["schedule.add", { prompt: "impossible", cron: "0 0 31 FEB *" }],
      ["schedule.add", { prompt: "bad minute", cron: "*/0 * * * *" }],
      ["schedule.add", { prompt: "wrong zone", cron: "0 9 * * *", timezone: "Europe/Paris" }],
      ["goal.set", { objective: "bad", max_turns: 0 }],
    ] as const) {
      const error = f.client.waitForEvent(e => e.type === "error" && e.session_id === session)
      f.client.send(command, payload)
      expect((await error).payload.message).toContain(command)
    }
    const snapshot = f.state(() => true)
    f.api.get()
    expect(await snapshot).toEqual({ goal: null, schedules: [] })
    expect(f.prompts).toEqual([])
  } finally { await f.close() }
}, 10000)

test("pipelined task requests reply privately with the state of each operation", async () => {
  const f = await fixture(() => [delta("unused")])
  const seen: string[] = []
  const observer = new DaemonClient({
    autoSpawn: false, workspace: f.workspace, socketPath: f.client.socketPath,
    onEvent: event => seen.push(event.type),
  })
  try {
    await observer.connect()
    const attached = observer.waitForEvent(e => e.type === "long_tasks.state" && e.session_id === session)
    observer.attachSession(session)
    await attached
    seen.length = 0
    const result = (id: string) => f.client.waitForEvent(e =>
      e.type === "long_tasks.result" && e.session_id === session && e.seq === 0 && e.payload.request_id === id)
    const replies = Promise.all([result("first"), result("read"), result("bad"), result("second")])
    f.client.send("schedule.add", { request_id: "first", every_seconds: 3600, prompt: "first prompt" })
    f.client.send("long_tasks.get", { request_id: "read" })
    f.client.send("schedule.remove", { request_id: "bad", id: "missing" })
    f.client.send("schedule.add", { request_id: "second", every_seconds: 3600, prompt: "second prompt" })
    const [first, read, bad, second] = await replies
    expect(first.payload.state.schedules).toHaveLength(1)
    expect(first.payload.state.schedules[0].prompt).toBe("first prompt")
    expect(read.payload.state).toEqual(first.payload.state)
    expect(bad.payload.error).toContain("UnknownSchedule")
    expect(second.payload.state.schedules).toHaveLength(2)
    expect(second.payload.state).toEqual(f.persisted())

    const drained = observer.waitForEvent(e => e.type === "rpc.flushed")
    observer.send("rpc.flush", { request_id: "observer" })
    await drained
    expect(seen.filter(type => type === "long_tasks.state")).toHaveLength(2)
    expect(seen).not.toContain("long_tasks.result")
  } finally {
    observer.close()
    await f.close()
  }
}, 10000)

test("an explicit workspace gate can reject model completion, return evidence, and then pass", async () => {
  const f = await fixture(() => [delta("Suggested replacement gate: touch model-supplied-command\n[GOAL_COMPLETE]")])
  try {
    // Use the same cross-platform command in the real session workspace.
    writeFileSync(join(f.workspace, "project-marker"), "fixture")
    const mode = f.client.waitForEvent(e => e.type === "mode.changed")
    f.client.setMode("full_access")
    await mode
    const done = f.state(s => s.goal?.status === "completed")
    f.api.setGoal("Verify the marker", {
      gate: 'test -f project-marker || exit 99; if test -f checked; then printf verified; else touch checked; echo "retry this check" >&2; exit 7; fi',
      max_gate: 2,
    })
    const g = (await done).goal!
    expect(g).toMatchObject({
      turns_used: 2, gate_attempts: 2, tokens_used: 22, reason: "User quality gate passed",
      last_gate: { status: "passed", exit_code: 0, sandbox: "none", stdout: "verified" },
    })
    expect(g.last_gate?.cwd.endsWith("/workspace")).toBe(true)
    const evidence = f.inputs[1]?.find(m => m.content?.startsWith("Daemon quality gate result"))
    expect(evidence?.role).toBe("assistant")
    expect(evidence?.content).toContain("retry this check")
    expect(evidence?.content).toContain('"exit_code":7')
    expect(f.persisted().goal?.last_gate).toEqual(g.last_gate)
    expect(await Bun.file(join(f.workspace, "model-supplied-command")).exists()).toBe(false)
  } finally { await f.close() }
}, 15000)

test("a gate times out even after closing its pipes, exhausts attempts, and can be cleared on resume", async () => {
  const f = await fixture(() => [delta("Done\n[GOAL_COMPLETE]")])
  try {
    const mode = f.client.waitForEvent(e => e.type === "mode.changed")
    f.client.setMode("full_access")
    await mode
    const done = f.state(s => s.goal?.status === "exhausted")
    f.api.setGoal("Verify process timeout", {
      gate: "exec >/dev/null 2>&1; sleep 45", gate_timeout_seconds: 1, max_gate: 1,
    })
    const goal = (await done).goal!
    expect(goal).toMatchObject({
      turns_used: 1, gate_attempts: 1, reason: "Quality gate attempt budget exhausted",
      last_gate: { status: "timed_out" },
    })
    expect(goal.last_gate!.duration_ms).toBeLessThan(4500)
    const resumed = f.state(s => s.goal?.status === "completed")
    f.api.resumeGoal({ gate: null })
    expect((await resumed).goal).toMatchObject({ gate_attempts: 0, gate: null, last_gate: null })
  } finally { await f.close() }
}, 12000)

test("a gate uses the current plan sandbox and cannot write the workspace", async () => {
  const f = await fixture(() => [delta("[GOAL_COMPLETE]")])
  try {
    const mode = f.client.waitForEvent(e => e.type === "mode.changed")
    f.client.setMode("plan")
    await mode
    const ended = f.state(s => s.goal?.status === "exhausted" || s.goal?.status === "failed")
    f.api.setGoal("Verify read-only mode", { gate: "touch forbidden-gate-write", max_gate: 1 })
    const g = (await ended).goal!
    expect(g.last_gate?.sandbox).toMatch(/^(read_only|unavailable)$/)
    expect(g.last_gate?.status).toBe(g.last_gate?.sandbox === "unavailable" ? "error" : "failed")
    expect(await Bun.file(join(f.workspace, "forbidden-gate-write")).exists()).toBe(false)
  } finally { await f.close() }
}, 10000)

test("pausing a goal interrupts its active shell gate and preserves the user's pause", async () => {
  const f = await fixture(() => [delta("[GOAL_COMPLETE]")])
  try {
    const mode = f.client.waitForEvent(e => e.type === "mode.changed")
    f.client.setMode("full_access")
    await mode
    f.api.setGoal("Interrupt quality gate", { gate: "touch gate-started; sleep 45" })
    await waitUntil(() => {
      try { readFileSync(join(f.workspace, "gate-started")); return true } catch { return false }
    })
    const done = f.state(s => s.goal?.status === "paused" && s.goal.last_gate?.status === "cancelled")
    f.api.pauseGoal()
    expect((await done).goal).toMatchObject({ turns_used: 1, gate_attempts: 1, reason: "Paused by user" })
    expect(f.prompts).toHaveLength(1)
  } finally { await f.close() }
}, 12000)

test("UTC cron coalesces missed days after restart and persists schedule pause and resume", async () => {
  const f = await fixture(() => [delta("Daily check complete")])
  try {
    const now = new Date()
    const hour = (now.getUTCHours() + 12) % 24
    const expr = `30 ${hour} * * *`
    const next = new Date(now)
    next.setUTCHours(hour, 30, 0, 0)
    if (next <= now) next.setUTCDate(next.getUTCDate() + 1)
    const added = f.state(s => s.schedules[0]?.cron === expr)
    f.api.cron(expr, "Daily check")
    const job = (await added).schedules[0]!
    expect(job).toMatchObject({ next_at_ms: next.valueOf(), every_seconds: null, at_ms: null, timezone: "UTC" })
    // Simulate five missed instants while the daemon has exclusive ownership released.
    await f.restartDetached(path => {
      const st = JSON.parse(readFileSync(path, "utf8")) as LongTasksState
      st.schedules[0]!.next_at_ms = next.valueOf() - 5 * 86_400_000
      writeFileSync(path, JSON.stringify(st))
    })
    await waitUntil(() => f.prompts.length >= 1 && f.persisted().schedules[0]?.next_at_ms === next.valueOf())
    const attached = await f.attach(false)
    expect(attached.schedules[0]).toMatchObject({ id: job.id, cron: expr, status: "scheduled", next_at_ms: next.valueOf() })
    const paused = f.state(s => s.schedules[0]?.status === "paused")
    f.api.pauseSchedule(job.id)
    expect((await paused).schedules[0]?.next_at_ms).toBeNull()
    await f.restartDetached()
    expect((await f.attach(false)).schedules[0]?.status).toBe("paused")
    const resumed = f.state(s => s.schedules[0]?.status === "scheduled")
    f.api.resumeSchedule(job.id)
    expect((await resumed).schedules[0]?.next_at_ms).toBe(next.valueOf())
    expect(f.prompts).toEqual(["Daily check"])
  } finally { await f.close() }
}, 15000)

test("pause then resume a running recurrence without its old turn changing the new schedule", async () => {
  const f = await fixture((_, n) => n === 1 ? "hold" : [delta("Checked")])
  try {
    const started = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.api.every(1, "Recurring")
    await started
    const id = f.persisted().schedules[0]!.id
    const paused = f.state(s => s.schedules[0]?.status === "paused")
    const scheduled = f.state(s => s.schedules[0]?.status === "scheduled")
    f.api.pauseSchedule(id)
    f.api.resumeSchedule(id)
    expect((await paused).schedules[0]?.next_at_ms).toBeNull()
    await scheduled
    await waitUntil(() => f.prompts.length >= 2 && f.persisted().schedules[0]?.status === "scheduled")
    expect(f.prompts).toEqual(["Recurring", "Recurring"])
    const removed = f.state(s => s.schedules.length === 0)
    f.api.remove(id)
    await removed
  } finally { await f.close() }
}, 12000)

test("fixed /loop runs immediately, reloads its default instructions, and expires across restart", async () => {
  const f = await fixture(() => [delta("Checked")])
  try {
    const dir = join(f.workspace, ".pylon")
    mkdirSync(dir)
    const path = join(dir, "loop.md")
    writeFileSync(path, "Check CI")
    const first = f.state(s => s.schedules[0]?.status === "scheduled" && f.prompts.length === 1)
    f.api.loop("", 1)
    const job = (await first).schedules[0]!
    writeFileSync(path, "Check review")
    await waitUntil(() => f.prompts.length >= 2 && f.persisted().schedules[0]?.status === "scheduled")
    expect(f.prompts.slice(0, 2)).toEqual(["Check CI", "Check review"])
    await f.restartDetached(path => {
      const state = JSON.parse(readFileSync(path, "utf8")) as LongTasksState
      state.schedules[0]!.loop_expires_at_ms = state.schedules[0]!.next_at_ms = Date.now() - 1
      writeFileSync(path, JSON.stringify(state))
    })
    await waitUntil(() => f.persisted().schedules[0]?.status === "completed")
    expect((await f.attach(false)).schedules[0]).toMatchObject({ id: job.id, next_at_ms: null })
    expect(f.prompts).toHaveLength(2)
  } finally { await f.close() }
}, 15000)

test("self-paced /loop honors the model delay, stops on completion and pauses on an invalid reply", async () => {
  const f = await fixture((_, n) => [delta(["Still building.\n[LOOP_WAIT 120]", "Build passed.\n[LOOP_STOP]", "[LOOP_WAIT 0]"][n - 1]!)])
  try {
    const started = Date.now()
    const scheduled = f.state(s => s.schedules[0]?.status === "scheduled" && (s.schedules[0].next_at_ms ?? 0) > started + 119000)
    f.api.loop("Check every PR")
    const job = (await scheduled).schedules[0]!
    expect(job.next_at_ms!).toBeLessThanOrEqual(Date.now() + 120000)
    expect(f.prompts[0]).toStartWith("Check every PR")
    await f.restartDetached(path => {
      const state = JSON.parse(readFileSync(path, "utf8")) as LongTasksState
      state.schedules[0]!.next_at_ms = Date.now()
      writeFileSync(path, JSON.stringify(state))
    })
    await waitUntil(() => f.persisted().schedules[0]?.status === "completed")
    expect((await f.attach(false)).schedules[0]).toMatchObject({ id: job.id, next_at_ms: null })
    const paused = f.state(s => s.schedules[1]?.status === "paused")
    f.api.loop("")
    expect((await paused).schedules[1]?.reason).toContain("valid loop delay")
    expect(f.prompts[2]).toContain("unfinished work")
  } finally { await f.close() }
}, 15000)

test("heartbeat steers exactly once before turn completion and follow-up waits for idle", async () => {
  const first = Promise.withResolvers<unknown[]>()
  const second = Promise.withResolvers<unknown[]>()
  const f = await fixture((_, n) => n === 1 ? first.promise : n === 2 ? second.promise : [delta("awake")])
  try {
    let finished = false
    const done = f.client.waitForEvent(e => e.type === "turn.finished", 10000).then(() => { finished = true })
    f.client.submitPrompt("foreground")
    await waitUntil(() => f.prompts.length === 1)
    const added = f.state(s => s.schedules.length === 2)
    for (const mode of ["follow_up", "steer"]) {
      f.client.send("schedule.add", { delivery_mode: mode, prompt: mode, every_seconds: 1 })
    }
    const [follow, steer] = (await added).schedules
    await waitUntil(() => Date.now() > steer!.next_at_ms!)
    expect(f.prompts).toEqual(["foreground"])
    first.resolve([delta("provisional answer")])
    await waitUntil(() => f.prompts.length >= 2)
    expect(finished).toBe(false)
    expect(f.prompts).toEqual(["foreground", "steer"])
    expect(f.persisted().schedules[1]).toMatchObject({ delivery_mode: "steer", status: "running", next_at_ms: null })
    // A slow model step spans another interval. It must still be able to finish.
    await Bun.sleep(1100)
    const rearmed = f.state(s => s.schedules[0]?.status === "scheduled" && s.schedules[0]?.next_at_ms !== follow!.next_at_ms && s.schedules[1]?.status === "scheduled")
    second.resolve([delta("done")])
    await done
    await rearmed
    expect(f.prompts).toEqual(["foreground", "steer", "follow_up"])
    expect(f.inputs[2]?.filter(i => i.role === "user" && i.content === "steer")).toHaveLength(1)
  } finally { first.resolve([]); second.resolve([]); await f.close() }
}, 15000)

test("heartbeat pause withdraws a due steer, resume wakes idle, restart never replays a claim", async () => {
  const first = Promise.withResolvers<unknown[]>()
  const f = await fixture((_, n) => n === 1 ? first.promise : "hold")
  try {
    f.client.submitPrompt("keep working")
    await waitUntil(() => f.prompts.length === 1)
    const added = f.state(s => s.schedules.length === 1)
    f.client.send("schedule.add", { delivery_mode: "steer", prompt: "!literal", every_seconds: 1 })
    const job = (await added).schedules[0]!
    await waitUntil(() => Date.now() > job.next_at_ms! + 250)
    const paused = f.state(s => s.schedules[0]?.status === "paused")
    f.api.pauseSchedule(job.id)
    await paused
    const idle = f.client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
    first.resolve([delta("done")])
    await idle
    expect(f.prompts).toEqual(["keep working"])
    const streaming = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.api.resumeSchedule(job.id)
    await streaming
    expect(f.prompts).toEqual(["keep working", "!literal"])
    await f.restartDetached()
    const restored = await f.attach(false)
    expect(restored.schedules[0]).toMatchObject({ status: "paused", delivery_mode: "steer", next_at_ms: null })
    expect(f.prompts).toHaveLength(2)
  } finally { first.resolve([]); await f.close() }
}, 15000)

test("heartbeat rejects invalid delivery modes, loops and one-shot triggers without a mutation", async () => {
  const f = await fixture(() => [delta("unused")])
  try {
    for (const [cmd, fields] of [
      ["schedule.add", { every_seconds: 1, delivery_mode: "typo" }],
      ["schedule.add", { at_ms: Date.now(), delivery_mode: "steer" }],
      ["loop.add", { every_seconds: 1, delivery_mode: "follow_up" }],
    ] as const) {
      const reply = f.client.waitForEvent(e => e.type === "long_tasks.result" && e.payload.request_id === "bad")
      f.client.send(cmd, { prompt: "invalid", request_id: "bad", ...fields })
      expect((await reply).payload.error).toBeTruthy()
    }
    const snapshot = f.state(() => true)
    f.api.get()
    expect((await snapshot).schedules).toEqual([])
  } finally { await f.close() }
})

test("Esc pauses due heartbeats without cancelling a separate ordinary schedule", async () => {
  const f = await fixture((_, n) => n === 1 ? "hold" : [delta("done")])
  try {
    const streaming = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.client.submitPrompt("blocked")
    await streaming
    const jobs = f.state(s => s.schedules.length === 3)
    for (const mode of ["steer", "follow_up"]) {
      f.client.send("schedule.add", { delivery_mode: mode, every_seconds: 1, prompt: mode })
    }
    f.api.at(Date.now(), "ordinary")
    const due = (await jobs).schedules[1]!.next_at_ms!
    await waitUntil(() => Date.now() > due)
    const finished = f.state(s => s.schedules[2]?.status === "completed")
    f.client.send("stream.interrupt")
    expect((await finished).schedules.map(job => job.status)).toEqual(["paused", "paused", "completed"])
    expect(f.prompts).toEqual(["blocked", "ordinary"])
  } finally { await f.close() }
}, 12000)

interface HeartbeatRow {
  agent_owned: boolean
  label: string | null
  session_id: string
  title: string
  workspace: string
  id: string
  status: string
  prompt: string
  delivery_mode: "steer" | "follow_up"
  every_seconds: number
  next_at_ms: number | null
  reason: string
}

async function heartbeatCatalog(client: DaemonClient, change?: { session_id: string; id: string; action: "pause" | "resume" | "stop" }) {
  const reply = client.waitForEvent<{ heartbeats: HeartbeatRow[] }>(e => e.type === "heartbeat.list_result" || e.type === "error")
  if (change) client.send("heartbeat.manage", change)
  else client.send("heartbeat.list")
  const event = await reply
  expect(event.type).toBe("heartbeat.list_result")
  expect(event.seq).toBe(0)
  expect(event).not.toHaveProperty("session_id")
  return event.payload.heartbeats
}

test("global heartbeat catalog spans workspaces, survives restart and keeps the caller attached", async () => {
  const f = await fixture(() => [delta("unused")])
  const workspace = join(f.workspace, "other")
  mkdirSync(workspace)
  const owner = new DaemonClient({ autoSpawn: false, workspace, socketPath: f.client.socketPath })
  try {
    expect(await heartbeatCatalog(f.client)).toEqual([])
    const local = f.state(s => s.schedules.length === 1)
    f.client.send("schedule.add", { every_seconds: 3600, delivery_mode: "steer", prompt: "local" })
    const localJob = (await local).schedules[0]!

    await owner.connect()
    const ready = owner.waitForEvent(e => e.type === "long_tasks.state" && e.session_id === "other-root")
    owner.createSession("Other project", "other-root")
    await ready
    const added = owner.waitForEvent<LongTasksState>(e => e.type === "long_tasks.state" && e.payload.schedules.length === 2)
    longTasks(owner).every(3600, "ordinary")
    owner.send("schedule.add", { every_seconds: 1800, delivery_mode: "follow_up", prompt: "remote" })
    const [ordinary, job] = (await added).payload.schedules
    const target = { session_id: "other-root", id: job!.id }
    const rows = await heartbeatCatalog(f.client)
    expect(rows).toHaveLength(2)
    expect(rows.find(row => row.id === job!.id)).toEqual({
      ...target, workspace, title: "Other project", prompt: "remote", delivery_mode: "follow_up", agent_owned: false, label: null,
      status: "scheduled", every_seconds: 1800, next_at_ms: job!.next_at_ms, reason: "",
    })
    const changed = owner.waitForEvent<LongTasksState>(e => e.type === "long_tasks.state" && e.payload.schedules[1]?.status === "paused")
    const paused = await heartbeatCatalog(f.client, { ...target, action: "pause" })
    expect(paused.find(row => row.id === job!.id)).toMatchObject({ status: "paused", next_at_ms: null, reason: "Paused by user" })
    expect((await changed).payload.schedules[0]).toEqual(ordinary!)
    const inspect = f.client.waitForEvent(e => e.type === "session.snapshot")
    f.client.send("session.inspect")
    expect((await inspect).payload.session_id).toBe(session)
    owner.close()

    await f.restartDetached()
    await f.client.connect()
    expect(await heartbeatCatalog(f.client)).toEqual(paused)
    const now = Date.now()
    const resumed = await heartbeatCatalog(f.client, { ...target, action: "resume" })
    const remote = resumed.find(row => row.id === job!.id)!
    expect(remote.status).toBe("scheduled")
    expect(remote.next_at_ms!).toBeGreaterThanOrEqual(now + 1800_000)
    const after = await heartbeatCatalog(f.client, { ...target, action: "stop" })
    expect(after.map(row => row.id)).toEqual([localJob.id])
    const stillThere = f.client.waitForEvent<LongTasksState>(e => e.type === "long_tasks.state" && e.session_id === target.session_id)
    f.client.attachSession(target.session_id)
    expect((await stillThere).payload.schedules).toEqual([ordinary!])
    expect(f.prompts).toEqual([])
  } finally { owner.close(); await f.close() }
}, 15000)

test("global heartbeat pause interrupts the selected worker without rearming the job", async () => {
  const f = await fixture(() => "hold")
  const observer = new DaemonClient({ autoSpawn: false, workspace: f.workspace, socketPath: f.client.socketPath })
  try {
    await observer.connect()
    const streaming = f.client.waitForEvent(e => e.type === "llm.text_delta")
    f.client.send("schedule.add", { every_seconds: 1, delivery_mode: "follow_up", prompt: "check" })
    await streaming
    const [row] = await heartbeatCatalog(observer)
    expect(row).toMatchObject({ session_id: session, status: "running", next_at_ms: null })
    const idle = f.client.waitForEvent(e => e.type === "daemon.status" && e.payload.state === "idle")
    const paused = await heartbeatCatalog(observer, { session_id: session, id: row!.id, action: "pause" })
    await idle
    expect(paused[0]).toMatchObject({ status: "paused", next_at_ms: null })
    expect(await heartbeatCatalog(observer)).toEqual(paused)
    expect(f.prompts).toEqual(["check"])
  } finally { observer.close(); await f.close() }
}, 12000)
