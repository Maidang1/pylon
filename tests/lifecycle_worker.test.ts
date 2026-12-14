import { expect, test } from "bun:test"
import { existsSync, readFileSync, realpathSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"
import { cliBinary } from "./helpers/cli"

const daemon = ["rpc", "--prime", "--daemon"]
const protocol = { name: "prime-agent.daemon", version: 7 }

test("worker create is idempotent, attach negotiates snapshots and reports stale cursors", async () => {
  await isolated(async ({ connect, ws }) => {
    const c = connect(daemon)
    await c.request("create", { thinking: "invalid" }, false)
    await c.request("create", { noSession: true, sessionPath: "saved" }, false)
    const info = (await c.request("create", { cwd: ws, name: "draft", thinking: "high", model: "first" })).data
    expect(info).toMatchObject({ sessionName: "draft", runtimeKind: "top-level", thinkingLevel: "high", attachedClients: 0 })
    expect(existsSync(info.sessionFile)).toBeTrue()
    expect(realpathSync(info.cwd)).toBe(realpathSync(ws))
    expect((await c.request("create", { name: "ignore", thinking: "bad" })).data).toMatchObject({
      sessionId: info.sessionId, sessionName: "draft",
    })
    const { data } = await c.request("attach")
    expect(data).toMatchObject({ protocol, activeSessionId: info.sessionId,
      client: { id: "anonymous", capabilities: ["attach_snapshot", "event_sequence"] },
      state: { attachedClients: 1 }, messages: [], replay: { status: "complete" },
    })
    expect(data.snapshot.state).toMatchObject({ sessionId: info.sessionId, sessionName: "draft" })
    const same = (await c.request("attach", { capabilities: ["slim_attach", "bogus"], resumeCursor: data.lastEventCursor })).data
    expect(same.snapshot.summary.attachedClients).toBe(1)
    expect(same.client.capabilities).toEqual(["slim_attach"])
    expect(same).not.toHaveProperty("messages")
    expect(same).not.toHaveProperty("state")
    expect(same.replay).toMatchObject({ status: "complete", fromCursor: data.lastEventCursor })
    await c.request("prompt_and_wait", { message: "hello" })
    const stale = (await c.request("attach", { resumeCursor: same.lastEventCursor })).data
    expect(stale.replay).toMatchObject({ status: "unavailable", reason: "event_replay_not_available" })
    expect(stale.messages).toEqual(stale.snapshot.messages)
    expect(stale.messages.map((m: Frame) => m.role)).toEqual(["user", "assistant"])
    const ahead = (await c.request("attach", { resumeCursor: { eventSequence: stale.lastEventSequence + 1 } })).data
    expect(ahead.replay.reason).toBe("resume_cursor_ahead_of_session")
    await c.end()
    const next = connect(daemon)
    const fresh = (await next.request("create", { sessionPath: info.sessionFile })).data
    expect(fresh.sessionId).toBe(info.sessionId)
    const reattached = (await next.request("attach", { resumeCursor: stale.lastEventCursor })).data
    expect(reattached.replay.reason).toBe("event_generation_changed")
    expect(reattached.snapshot.messages.map((m: Frame) => m.role)).toEqual(["user", "assistant"])
  })
}, 35_000)

test("detaching a client releases only its own leases, including routed envelope ownership", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    for (const clientId of ["a", "b"]) {
      await c.request("attach", { clientId })
      await c.request("acquire_session_input_pause", { clientId, leaseKey: "review" })
    }
    await c.request("follow_up", { message: "once" })
    c.send({ type: "command", protocol, id: "bye", clientId: "b", command: { type: "detach", clientId: "a" } })
    expect((await c.until("response", "bye")).frame.success).toBeTrue()
    await c.request("detach", { clientId: "b" })
    expect((await c.request("attach", { clientId: "a" })).data.state.attachedClients).toBe(1)
    expect(calls).toHaveLength(0)
    await c.request("detach", { clientId: "a" })
    await c.request("wait_for_idle", { timeoutMs: 10000 })
    expect(calls.map(m => m.input.at(-1).content)).toEqual(["once"])
  })
}, 35_000)

test("update_snapshot durably parks both queued lanes and prevents duplicate admissions after restart", async () => {
  await isolated(async ({ home, ws, env, connect, calls }) => {
    const c = connect(daemon)
    await c.request("acquire_session_input_pause", { leaseKey: "review" })
    await c.request("steer", { message: "drop", admissionId: "a" })
    await c.request("follow_up", { message: "keep", admissionId: "b", images: [{ type: "image", mimeType: "image/png", data: "aGVsbG8=" }] })
    const snap = (await c.request("update_snapshot")).data
    expect(snap).toMatchObject({ busy: false, compacting: false, runtimeMetadata: { kind: "top-level", rlmDepth: 0 },
      queue: { steering: ["drop"], followUps: ["keep"], actions: { queuedCount: 2, queuedInputSuspended: true } } })
    const file = join(home, "session-artifacts", snap.sessionId, "rpc-queue.json")
    expect(JSON.parse(readFileSync(file, "utf8")).followUps[0].images).toEqual(["data:image/png;base64,aGVsbG8="])
    await c.request("cancel_prompt_admission", { admissionId: "a", cancelOwned: true })
    await c.end()
    const stop = Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env })
    expect(await stop.exited).toBe(0)
    const next = connect([...daemon, "--session", snap.sessionId])
    const restored = (await next.request("attach")).data
    expect(restored.snapshot.state.sessionActions).toMatchObject({ steering: [], followUps: ["keep"], queuedInputSuspended: true })
    expect(calls).toHaveLength(0)
    expect((await next.request("cancel_prompt_admission", { admissionId: "b" })).data.status).toBe("owned")
    await next.request("resume_queue")
    await next.request("wait_for_idle", { timeoutMs: 10000 })
    expect(calls).toHaveLength(1)
    expect(JSON.stringify(calls[0]!.input)).toContain("data:image/png;base64,aGVsbG8=")
    await next.end()
    const final = connect(daemon)
    expect((await final.request("attach", { activeSessionId: snap.sessionId })).data.snapshot.state.sessionActions.queuedCount).toBe(0)
    expect(calls).toHaveLength(1)
  })
}, 35_000)

test("kill archives only the selected root, cancels schedules and interrupts the live turn", async () => {
  await isolated(async ({ connect, release }) => {
    const first = connect(daemon)
    const other = connect(daemon)
    const root = (await first.request("create", { name: "stop-me" })).data
    const peer = (await other.request("create", { name: "keep-me" })).data
    const job = (await first.request("add_schedule", { schedule: "every 2 hours", prompt: "later" })).data.job
    await first.request("kill", { activeSessionId: peer.sessionId }, false)
    await first.request("prompt", { message: "wait" })
    await first.until("message_update")
    await first.request("follow_up", { message: "never deliver" })
    const stopped = await first.request("kill")
    expect(stopped.seen).toContainEqual(expect.objectContaining({ type: "agent_end", aborted: true }))
    expect(stopped.seen).toContainEqual({ type: "session_closed", activeSessionId: root.sessionId, reason: "killed" })
    expect(await first.proc.exited).toBe(0)
    release()
    expect(readFileSync(root.sessionFile, "utf8")).toContain('"archived":true')
    const list = await other.request("list_schedules", { includeInactive: true })
    expect(list.data.jobs.find((row: Frame) => row.id === job.id)?.status).toBe("cancelled")
    await other.request("prompt_and_wait", { message: "still works" })
    expect((await other.request("get_state")).data.sessionId).toBe(peer.sessionId)
  })
}, 35_000)

test("worker shutdown leaves the session live on disk and preserves future schedules and unsent work", async () => {
  await isolated(async ({ connect, release, calls }) => {
    const first = connect(daemon)
    const { sessionFile, sessionId } = (await first.request("create", { name: "resume-me" })).data
    const { job } = (await first.request("add_schedule", { schedule: "every 2 hours", prompt: "later" })).data
    await first.request("prompt", { message: "wait" })
    await first.until("message_update")
    await first.request("follow_up", { message: "next" })
    await first.request("shutdown", { daemonShutdown: true })
    expect(await first.proc.exited).toBe(0)
    release()
    expect(readFileSync(sessionFile, "utf8")).not.toContain('"archived":true')
    const next = connect([...daemon, "--session", sessionId])
    const snap = (await next.request("update_snapshot")).data
    expect(snap.queue.followUps).toEqual(["next"])
    expect(snap.queue.steering).toHaveLength(1)
    expect(snap.queue.steering[0]).toContain("interrupted task")
    expect((await next.request("list_schedules")).data.jobs.map((row: Frame) => row.id)).toContain(job.id)
    expect(calls).toHaveLength(1)
  })
}, 35_000)

test("temporary worker create isolates its transcript from saved roots", async () => {
  await isolated(async ({ connect, home, calls }) => {
    const c = connect(daemon)
    const { sessionId, sessionFile } = (await c.request("create", { noSession: true, name: "temporary" })).data
    expect(sessionFile).toBeUndefined()
    await c.request("prompt_and_wait", { message: "temporary prompt" })
    expect((await c.request("attach")).data.snapshot.messages.map((m: Frame) => m.role)).toEqual(["user", "assistant"])
    expect((await c.request("update_snapshot")).data.sessionFile).toBeUndefined()
    await c.request("shutdown")
    expect(await c.proc.exited).toBe(0)
    expect(calls).toHaveLength(1)
    expect(existsSync(join(home, "sessions", sessionId + ".jsonl"))).toBeFalse()
    expect(existsSync(join(home, "session-artifacts", sessionId))).toBeFalse()
    await connect(daemon).request("attach", { activeSessionId: sessionId }, false)
  })
}, 35_000)

test("an explicit sessionDir selects an independent journal and can reopen it by ID", async () => {
  await isolated(async ({ connect, ws, home, env }) => {
    const dir = join(ws, "alternate")
    try {
      const c = connect(daemon)
      const { sessionId, sessionFile } = (await c.request("create", { sessionDir: "alternate" })).data
      expect(realpathSync(sessionFile)).toBe(realpathSync(join(dir, sessionId + ".jsonl")))
      await c.request("prompt_and_wait", { message: "stored separately" })
      await c.end()
      const again = connect(daemon)
      const summary = (await again.request("create", { sessionDir: dir, sessionPath: sessionId })).data
      expect(summary.sessionId).toBe(sessionId)
      expect((await again.request("attach")).data.snapshot.messages).toHaveLength(2)
      expect(existsSync(join(home, "sessions", sessionId + ".jsonl"))).toBeFalse()
      await again.end()
    } finally {
      if (existsSync(join(dir, "pylond.sock.pid"))) {
        const child = Bun.spawn([cliBinary, "--session-dir", dir, "shutdown", "--force", "--json"], { cwd: ws, env })
        expect(await child.exited).toBe(0)
      }
    }
  })
}, 35_000)

test("unsent actions survive abrupt controller loss without an explicit snapshot and release the lease after consumption", async () => {
  await isolated(async ({ connect, calls, home }) => {
    const owner = connect(daemon)
    const { sessionId } = (await owner.request("create")).data
    const observer = connect([...daemon, "--session", sessionId])
    await observer.request("attach")
    await owner.request("acquire_session_input_pause", { leaseKey: "typing" })
    await observer.request("acquire_session_input_pause", { leaseKey: "typing" })
    await owner.request("follow_up", { message: "unsent" })
    await observer.request("follow_up", { message: "collision" }, false)
    expect((await observer.request("get_queue")).data.followUp).toEqual([])
    owner.proc.kill("SIGKILL")
    await owner.proc.exited
    await observer.request("follow_up", { message: "stale" }, false)
    await observer.end()
    const next = connect([...daemon, "--session", sessionId])
    expect((await next.request("attach")).data.snapshot.state.sessionActions).toMatchObject({
      followUps: ["unsent"], queuedInputSuspended: true,
    })
    expect(calls).toHaveLength(0)
    await next.request("resume_queue")
    await next.request("wait_for_idle", { timeoutMs: 10000 })
    const path = join(home, "session-artifacts", sessionId, "rpc-queue.json")
    expect(existsSync(path)).toBeFalse()
    await next.request("update_snapshot")
    const other = connect([...daemon, "--session", sessionId])
    expect((await other.request("attach")).data.state.sessionActions.queuedCount).toBe(0)
    expect(calls.map(m => m.input.at(-1).content)).toEqual(["unsent"])
  })
}, 35_000)
