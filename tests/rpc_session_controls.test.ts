import { expect, test } from "bun:test"
import { mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

test("Prime daemon changes depth and service tier, and reloads local commands without a new session", async () => {
  await isolated(async ({ connect, home, calls }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const id = (await c.request("get_state")).data.sessionId
    const status = "get_rlm_max_depth_status"
    expect((await c.request(status)).data).toEqual({ maxDepth: 2, source: "default" })
    for (const maxDepth of [null, -1, 1.2, 2 ** 32]) await c.request("set_rlm_max_depth", { maxDepth }, false)
    await c.request("set_rlm_max_depth", { maxDepth: 13, activeSessionId: "other" }, false)
    expect((await c.request("set_rlm_max_depth", { maxDepth: 13, global: true })).data)
      .toEqual({ maxDepth: 13, source: "chat", globalSaved: true })
    expect((await c.request(status)).data).toEqual({ maxDepth: 13, source: "chat" })
    expect((await c.request("set_rlm_max_depth", { maxDepth: 0 })).data.globalSaved).toBeFalse()
    expect(JSON.parse(readFileSync(join(home, "config.json"), "utf8")).rlm_max_depth).toBe(13)
    await c.request("set_service_tier", { serviceTier: "unknown" }, false)
    const change = await c.request("set_service_tier", { serviceTier: "priority" })
    expect(change.seen).toContainEqual({ type: "service_tier_changed", serviceTier: "priority" })
    const repeated = await c.request("set_service_tier", { serviceTier: "priority" })
    expect(repeated.seen.some(e => e.type === "service_tier_changed")).toBeFalse()
    expect((await c.request("get_state")).data.serviceTier).toBe("priority")
    await c.request("prompt", { message: "verify tier" })
    await c.until("agent_end")
    expect(calls.at(-1)?.service_tier).toBe("priority")
    expect(JSON.parse(readFileSync(join(home, "config.json"), "utf8")).service_tier).not.toBe("priority")
    const skill = join(home, "skills", "fresh-skill")
    mkdirSync(skill, {recursive:true})
    writeFileSync(join(skill, "SKILL.md"), "---\nname: fresh-skill\ndescription: check reload\n---\nUse this command.\n")
    await c.request("reload")
    expect((await c.request("get_commands")).data.commands.some((row: Frame) => row.name === "skill:fresh-skill")).toBeTrue()
    expect((await c.request("get_state")).data.sessionId).toBe(id)
    expect((await c.request("get_last_assistant_text")).data.text).toBe("mock reply")
    await c.request("new_session")
    expect((await c.request(status)).data).toEqual({ maxDepth: 13, source: "global" })
  })
}, 45_000)

test("Prime daemon refuses live child deletion, cancels once and retires only a settled direct child", async () => {
  await isolated(async ({ connect, release }) => {
    const owner = "control-child"
    const native = connect(["rpc"])
    native.send({ type: "session.create", payload: { session_id: owner } })
    await native.until("session.snapshot")
    native.send({ type: "prompt.submit", payload: { text: '!await rlm.spawn("wait", name="reader", background=True, owned_paths=[])' } })
    const cell = await native.until("ptc.exec_end")
    expect(cell.frame.payload.ok, cell.frame.payload.error).toBeTrue()
    await native.until("turn.finished")
    const c = connect(["rpc", "--prime", "--daemon", "--session", owner])
    const children = async () => (await c.request("get_rlm_children")).data.children
    const [row] = await children()
    expect(row.name).toBe("reader")
    const wait = {waitForRlmQuiescence: true, timeoutMs: 0}
    expect((await c.request("wait_for_idle", wait)).data).toEqual({timedOut: true})
    expect((await c.request("wait_for_idle", {timeoutMs: 0})).data).toBeUndefined()
    const cancel = "cancel_rlm_child", del = "delete_rlm_subagent"
    const child = { childId: row.id }
    await c.request(cancel, {}, false)
    await c.request(del, {}, false)
    expect((await c.request(cancel, {childId:"unknown"})).data).toEqual({cancelled:false})
    expect((await c.request(del, {childId:"reader"})).data).toEqual({deleted:false})
    expect((await c.request(del, child)).data).toEqual({deleted:false, reason:"running"})
    expect((await c.request(cancel, child)).data).toEqual({cancelled:true})
    expect((await c.request(cancel, child)).data).toEqual({cancelled:false})
    release()
    expect((await c.request(del, child)).data).toEqual({deleted:true})
    expect((await c.request(del, child)).data).toEqual({deleted:false})
    expect(await children()).toEqual([])
    expect((await c.request("wait_for_idle", wait)).data).toBeUndefined()
  })
}, 45_000)

test("Prime turn waits keep stdio responsive, correlate the final event and report the latest error", async () => {
  await isolated(async ({ connect, release }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    await c.request("wait_for_idle", { timeoutMs: -1 }, false)
    await c.request("wait_for_idle", { waitForRlmQuiescence: "no" }, false)
    await c.request("prompt_and_wait", {}, false)
    c.send({ type: "prompt_and_wait", id: "blocked", message: "wait" })
    const start = await c.until("agent_start")
    expect(start.seen.some(x => x.id === "blocked")).toBeFalse()
    await c.request("prompt_and_wait", { message: "another" }, false)
    expect((await c.request("wait_for_idle", {timeoutMs: 30})).data).toEqual({timedOut: true})
    c.send({ type: "wait_for_idle", id: "second", timeoutMs: 10_000 })
    expect((await c.request("get_state")).data.isStreaming).toBeTrue()
    release()
    const done = await c.until("response", "blocked")
    expect(done.frame).toMatchObject({command: "prompt_and_wait", success: true})
    expect(done.seen.filter(x => x.type === "agent_end")).toHaveLength(1)
    expect((await c.until("response", "second")).frame.data).toBeUndefined()
    const failed = await c.request("prompt_and_wait", {message: "fail"}, false)
    const status = (await c.request("wait_for_headless_completion")).data
    expect(status).toMatchObject({enabled: false, outstandingBackgroundJobs: 0, reason: "disabled"})
    expect(status.lastTurnError).toBeTruthy()
    expect(status.lastTurnError).toBe(failed.frame.error)
    await c.request("prompt_and_wait", {message: "recovered"})
    expect((await c.request("wait_for_headless_completion")).data.lastTurnError).toBeUndefined()
  })
}, 45_000)

test("Prime reads a piped prompt to completion and reports the actual autonomous gate", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(["rpc", "--prime", "--daemon", "--autonomous-gate", "true", "--autonomous-max-turns", "2"])
    c.send({ type: "prompt_and_wait", id: 10, message: "finish" })
    c.send({ type: "wait_for_headless_completion", id: "gate" })
    const closed = c.end()
    const { frame, seen } = await c.until("response", "gate")
    expect(seen.filter(x => x.id === 10)).toEqual([{type: "response", command: "prompt_and_wait", id: 10, success: true}])
    expect(frame.data).toMatchObject({
      enabled: true, turnsUsed: 1, limits: {maxTurns: 2},
      gates: {commands: ["true"]}, gateAttempts: {true: 0}, reason: "gatePassed",
    })
    expect(await closed).toBe(0)
  })
}, 45_000)

test("Prime abort_and_send_queued runs pending input once before reporting idle", async () => {
  await isolated(async ({ connect, calls, release }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    await c.request("prompt", {message: "wait"})
    await c.until("message_update")
    await c.request("follow_up", {message: "after abort"})
    const abort = await c.request("abort_and_send_queued")
    const idle = await c.request("wait_for_idle", {timeoutMs: 10_000})
    expect(idle.data).toBeUndefined()
    expect(idle.seen.some(row => row.id === abort.frame.id)).toBeFalse()
    expect(calls.map(x => x.input.filter((row: Frame) => row.role === "user").at(-1)?.content)).toEqual(["wait", "after abort"])
    expect((await c.request("get_state")).data.sessionActions.queuedCount).toBe(0)
    release()
  })
}, 45_000)

test("Prime renames a live root or an exact saved journal without moving the controller", async () => {
  await isolated(async ({ connect, ws }) => {
    const c = connect(["rpc", "--prime", "--daemon"])
    const first = (await c.request("get_state")).data
    const { data, seen } = await c.request("rename", { name: "  check parser  " })
    expect(data).toMatchObject({ sessionName: "check parser", activeSessionId: first.sessionId, cwd: realpathSync(ws) })
    expect(seen).toContainEqual({ type: "session_info_changed", name: "check parser" })
    await c.request("new_session")
    const second = (await c.request("get_state")).data
    const rename = "rename_saved_session"
    await c.request(rename, { name: "wrong", sessionPath: join(ws, first.sessionId + ".jsonl") }, false)
    await c.request(rename, { name: "wrong", sessionPath: join(first.sessionFile, "..", "no-such-id.jsonl") }, false)
    await c.request(rename, { name: " ", sessionPath: first.sessionFile }, false)
    const prior = await c.request(rename, { name: "reviewed", sessionPath: first.sessionFile })
    expect(prior.seen.some(row => row.type === "session_info_changed")).toBeFalse()
    expect((await c.request("get_state")).data.sessionId).toBe(second.sessionId)
    await c.request(rename, { name: "in progress", sessionPath: second.sessionFile })
    expect((await c.request("get_state")).data.sessionName).toBe("in progress")
    await c.request("switch_session", { sessionPath: first.sessionId })
    expect((await c.request("get_state")).data.sessionName).toBe("reviewed")
  })
}, 45_000)

test("model cycling wraps backwards and reasoning cycling uses the selected model's supported levels", async () => {
  await isolated(async ({ connect, env }) => {
    const ids = ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"]
    const catalog = Bun.serve({
      hostname: "127.0.0.1", port: 0,
      fetch: () => Response.json({ models: ids.map(id => ({ name: "models/" + id, supportedGenerationMethods: ["generateContent"] })) }),
    })
    try {
      Object.assign(env, { GEMINI_API_KEY: "fixture", GEMINI_BASE_URL: catalog.url.origin })
      const c = connect(["rpc", "--prime", "--daemon", "--provider", "gemini", "--model", ids[0]!])
      const models: string[] = (await c.request("get_available_models")).data.models.map((m: Frame) => m.id)
      expect(models).toHaveLength(3)
      const first = (await c.request("get_state")).data
      const index = models.indexOf(first.model.id)
      expect(index).toBeGreaterThanOrEqual(0)
      const previous = (await c.request("cycle_model", { direction: "backward" })).data.model
      expect(previous.id).toBe(models[(index + 2) % 3])
      expect((await c.request("cycle_model")).data.model.id).toBe(first.model.id)
      const select = (modelId: string) => c.request("set_model", { provider: "google", modelId })
      await select("gemini-2.5-pro")
      await c.request("set_thinking_level", { level: "high" })
      expect((await c.request("cycle_thinking_level")).data.level).toBe("minimal")
      await select("gemini-2.5-flash")
      await c.request("set_thinking_level", { level: "high" })
      expect((await c.request("cycle_thinking_level")).data.level).toBe("off")
      await select("gemini-2.0-flash")
      expect((await c.request("cycle_thinking_level")).data).toBeNull()
      expect((await c.request("get_state")).data.sessionId).toBe(first.sessionId)
    } finally {
      catalog.stop(true)
    }
  })
}, 35_000)
