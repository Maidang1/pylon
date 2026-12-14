import { expect, test } from "bun:test"
import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("global RLM depth applies to new roots and restored journals without a chat override", async () => {
  await withSessionDaemon(async ({ home, request, snapshot, restart }) => {
    const config = join(home, "config.json")
    const before = JSON.parse(readFileSync(config, "utf8"))
    const depth = async (payload = {}) => (await request("rlm.depth", payload, "rlm.depth_result")).payload
    const create = (session_id: string) => snapshot("session.create", { session_id })
    await create("legacy")
    await request("session.rename", { title: "Existing journal" }, "session.renamed")
    expect(await depth()).toMatchObject({ depth: 512, source: "env", global_saved: false })
    for (const value of [0, 2]) {
      await create(`explicit-${value}`)
      expect(await depth({ depth: value })).toMatchObject({ depth: value, source: "chat", global_saved: false })
    }
    expect(JSON.parse(readFileSync(config, "utf8"))).toEqual(before)
    await create("setter")
    const max = 4_294_967_295
    expect(await depth({ depth: max, global: true })).toMatchObject({ depth: max, source: "chat", global_saved: true })
    expect(JSON.parse(readFileSync(config, "utf8"))).toEqual({ ...before, rlm_max_depth: max })
    expect((await create("fresh")).payload.max_depth).toBe(max)
    expect(await depth()).toMatchObject({ depth: max, source: "global", global_saved: false })
    await snapshot("session.attach", { session_id: "legacy" })
    expect(await depth()).toMatchObject({ depth: 512, source: "env" })

    await restart("SIGKILL")
    for (const [session_id, value, source] of [
      ["legacy", max, "global"], ["setter", max, "chat"], ["explicit-0", 0, "chat"], ["explicit-2", 2, "chat"],
    ] as const) {
      expect((await snapshot("session.attach", { session_id })).payload.max_depth).toBe(value)
      expect(await depth()).toMatchObject({ depth: value, source })
    }
  }, { RLM_MAX_DEPTH: "512" })
}, 30_000)

test("children retain the spawn-time limit across parent edits and deep journal recovery", async () => {
  await withSessionDaemon(async ({ home, ws, request, snapshot, restart, waitForIdle }) => {
    const attach = (session_id: string) => snapshot("session.attach", { session_id })
    const depth = async (payload = {}) => (await request("rlm.depth", payload, "rlm.depth_result")).payload
    await snapshot("session.create", { session_id: "level0", subagent_effort: "high" })
    await depth({ depth: 10 })
    const [, spawned] = await Promise.all([waitForIdle(15000), request("prompt.submit", {
      text: '!print((await rlm.spawn("one child", background=False))["session_id"])',
    }, "ptc.exec_end")])
    expect(spawned.payload.error || spawned.payload.ok).toBe(true)
    const child = String(spawned.payload.stdout).trim()
    await depth({ depth: 0 })
    expect((await attach(child)).payload.max_depth).toBe(10)
    expect(await depth()).toMatchObject({ depth: 10, source: "inherited" })

    // Seed legacy descendants without running ten simultaneous kernels.
    let parent_id = child
    for (let n = 2; n <= 10; n++) {
      const dir = join(home, "session-artifacts", parent_id, "rlm")
      mkdirSync(dir, { recursive: true })
      const header = { type: "session", id: "level" + n, parent_id, workspace: ws, rlm_depth: n, created_at_ms: Date.now() }
      writeFileSync(join(dir, header.id + ".jsonl"), JSON.stringify(header) + "\n")
      parent_id = header.id
    }
    await restart()
    expect((await attach("level10")).payload).toMatchObject({ max_depth: 10, subagent_effort: "off" })
    expect(await depth()).toMatchObject({ depth: 10, source: "inherited" })
    await depth({ depth: 512 })
    expect((await attach("level0")).payload.max_depth).toBe(0)
    await restart()
    await attach("level10")
    expect(await depth()).toMatchObject({ depth: 512, source: "chat" })
    expect((await attach(child)).payload.max_depth).toBe(10)
  })
}, 30_000)

test("a global depth of zero survives restart and actually prevents delegation", async () => {
  await withSessionDaemon(async ({ request, snapshot, restart }) => {
    await snapshot("session.create", { session_id: "disable" })
    for (const depth of [-1, 4_294_967_296]) {
      expect((await request("rlm.depth", { depth, global: true }, "error")).payload.message).toContain("RlmDepthOutOfRange")
    }
    expect((await request("rlm.depth", { global: true }, "error")).payload.message).toContain("MissingDepth")
    expect((await request("rlm.depth", {}, "rlm.depth_result")).payload).toMatchObject({ depth: 2, source: "default" })
    expect((await request("rlm.depth", { depth: 0, global: true }, "rlm.depth_result")).payload.global_saved).toBe(true)
    await restart()
    expect((await snapshot("session.create", { session_id: "no-spawn" })).payload.max_depth).toBe(0)
    const end = await request("prompt.submit", { text: '!await rlm.spawn("blocked")' }, "ptc.exec_end")
    expect(end.payload.error).toContain("maximum subagent depth (0) reached")
  }, { RLM_MAX_DEPTH: "0" })
}, 30_000)

test("failed global save reports the error and keeps the durable chat change only", async () => {
  await withSessionDaemon(async ({ home, request, snapshot, restart }) => {
    await snapshot("session.create", { session_id: "writer" })
    const config = join(home, "config.json")
    const original = readFileSync(config, "utf8")
    writeFileSync(config, "invalid")
    const result = await request("rlm.depth", { depth: 5, global: true }, "rlm.depth_result")
    expect(result.payload).toMatchObject({ depth: 5, source: "chat", global_saved: false, global_error: "InvalidConfigJson" })
    expect(readFileSync(config, "utf8")).toBe("invalid")
    expect((await snapshot("session.create", { session_id: "unaffected" })).payload.max_depth).toBe(2)
    writeFileSync(config, original)
    await restart()
    expect((await snapshot("session.attach", { session_id: "writer" })).payload.max_depth).toBe(5)
  })
}, 30_000)
