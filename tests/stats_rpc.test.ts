import { expect, test } from "bun:test"
import { readFileSync, writeFileSync } from "node:fs"
import { dirname, join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("Prime daemon projects the selected session's creation time, settings and live actions", async () => {
  await isolated(async ({ connect, home, release }) => {
    const c = connect(daemon)
    const state = (await c.request("get_state")).data
    const activeSessionId = state.sessionId
    const { header } = (await c.request("get_session_header", { activeSessionId })).data
    expect(header).toMatchObject({ type: "session", version: 3, id: activeSessionId, rlmDepth: 0 })
    await c.request("get_session_header", { activeSessionId: "other" }, false)
    await c.request("set_session_name", { name: "local run" })
    await c.request("set_thinking_level", { level: "high" })
    const initial = (await c.request("get_connection_state")).data
    expect(initial).toMatchObject({
      activeSessionId, sessionId: activeSessionId, sessionName: "local run", cwd: header.cwd,
      sessionFile: state.sessionFile, sessionDir: dirname(state.sessionFile), model: state.model,
      thinkingLevel: "high", serviceTier: "auto", isStreaming: false, isCompacting: false,
      isBashRunning: false, retryAttempt: 0, heartbeat: null, messageCount: 0, compactionCount: 0,
      sessionActions: { queuedCount: 0 }, goal: { active: false }, autoCompactionEnabled: true,
    })
    expect(initial.availableThinkingLevels).toContain("high")
    expect(initial).not.toHaveProperty("contextUsage")
    writeFileSync(join(home, "models.json"), JSON.stringify({ providers: {
      [state.model.provider]: { models: [{ id: state.model.id, contextWindow: 64000 }] },
    } }))
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    await c.request("follow_up", { message: "next" })
    const busy = (await c.request("get_connection_state")).data
    expect(busy).toMatchObject({ isStreaming: true, sessionActions: { queuedCount: 1, followUps: ["next"] } })
    release()
    await c.until("agent_end")
    // Pylond materializes the journal on the first recorded event.
    const native = JSON.parse(readFileSync(state.sessionFile, "utf8").split("\n")[0]!)
    expect(header.cwd).toBe(native.workspace)
    expect(Date.parse(header.timestamp)).toBe(native.created_at_ms)
    expect((await c.request("get_session_header")).data.header).toEqual(header)
    const after = (await c.request("get_connection_state")).data
    expect(after.leafId).toBeTruthy()
    expect(after.messageCount).toBe(4)
    expect(after.contextUsage).toMatchObject({ tokens: 6, contextWindow: 64000 })
    const tree = (await c.request("get_context_tree")).data
    expect(tree).toMatchObject({ id: "root", status: "active", label: "local run", children: [],
      contextUsage: after.contextUsage, ownUsage: { input: 12, output: 6, totalTokens: 18 }, subtaskCount: 0 })
    expect(tree.totalUsage).toEqual(tree.ownUsage)
    expect(tree.ownUsage.unpricedRequests).toBe(2)
  })
}, 45_000)

test("Prime daemon filters history before paging and keeps projection IDs across filters", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(daemon)
    const state = (await c.request("get_state")).data
    await c.request("set_service_tier", { serviceTier: "flex" })
    await c.request("prompt", { message: "use-tool" })
    const { messages } = (await c.until("agent_end")).frame
    const { context } = (await c.request("get_session_context")).data
    expect(context).toEqual({ messages, thinkingLevel: state.thinkingLevel, serviceTier: "flex",
      model: { provider: state.model.provider, modelId: state.model.id } })
    const page = async (fields: Frame) => (await c.request("get_session_messages", fields)).data
    const all = await page({ start: 0, limit: 10, roles: ["*"], sessionFile: state.sessionFile })
    expect(all.total).toBe(4)
    expect(all.messages.map((row: Frame) => row.message)).toEqual(messages)
    expect(new Set(all.messages.map((row: Frame) => row.id)).size).toBe(4)
    expect(await page({ roles: ["ass*", "tool?esult"], start: -2, limit: 1 })).toEqual({
      total: 3, messages: [{ ...all.messages[2], index: 1 }],
    })
    expect(await page({ roles: ["assistant"], start: -20, limit: 0 })).toEqual({ total: 2, messages: [] })
    expect(await page({ roles: [], start: 0, limit: 5 })).toEqual({ total: 0, messages: [] })
    for (const invalid of [{ roles: ["["] }, { roles: "user" }, { limit: -1 }, { sessionFile: "foreign" }])
      await c.request("get_session_messages", invalid, false)
    const stdio = connect(["rpc", "--prime"])
    await stdio.request("get_session_context", {}, false)
  })
}, 45_000)

test("Prime context tree keeps each RLM child's own bill separate from the root", async () => {
  await isolated(async ({ connect, home, origin }) => {
    const path = join(home, "config.json")
    const config = JSON.parse(readFileSync(path, "utf8"))
    config.model_prices = { responses: { first: { input: 2, output: 9, base_url: origin + "/v1" } } }
    writeFileSync(path, JSON.stringify(config))
    const native = connect(["rpc"])
    const owner = "stats-owner"
    native.send({ type: "session.create", payload: { session_id: owner } })
    await native.until("session.snapshot")
    native.send({ type: "prompt.submit", payload: {
      text: '!await rlm.spawn("review code", name="reviewer", background=False, owned_paths=[])',
    } })
    const cell = (await native.until("ptc.exec_end")).frame.payload
    expect(cell.ok, cell.error).toBeTrue()
    await native.until("turn.finished")
    const c = connect([...daemon, "--session", owner])
    const roster = (await c.request("get_rlm_children")).data.children
    const tree = (await c.request("get_context_tree")).data
    expect(tree.subtaskCount).toBe(1)
    expect(tree.children).toHaveLength(1)
    const child = tree.children[0]
    expect(child).toMatchObject({ id: roster[0].id, label: "reviewer", status: "done", children: [],
      subtaskCount: 0, ownUsage: { input: 6, output: 3, totalTokens: 9, requests: 1 } })
    expect(child.ownUsageByModel[0]).toMatchObject({ id: "first", ownUsage: child.ownUsage })
    expect(child.totalUsage).toEqual(child.ownUsage)
    expect(child.ownUsage.unpricedRequests).toBe(0)
    expect(child.ownUsage.cost.total).toBeCloseTo(39 / 1_000_000, 10)
    expect(tree.totalUsage.cost.total).toBeCloseTo(tree.ownUsage.cost.total + child.ownUsage.cost.total, 10)
    expect(tree.totalUsage.totalTokens).toBe(tree.ownUsage.totalTokens + 9)
    expect(tree.totalUsage.requests).toBe(tree.ownUsage.requests + 1)
  })
}, 45_000)
