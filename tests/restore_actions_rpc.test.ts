import { expect, test } from "bun:test"
import { mkdirSync, readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"
import { cliBinary } from "./helpers/cli"

const daemon = ["rpc", "--prime", "--daemon"]
const image = { type: "image", mimeType: "image/gif", data: "R0lGODlh" }

function turn(id: string, text: string, delivery = "when_run_idle", images: Frame[] = []) {
  const content = images.length ? [{ type: "text", text }, ...images] : text
  return {
    id, source: "user", delivery, wake: "wake",
    payload: {
      kind: "turn", text, images, queueVisible: true,
      executionPolicy: { preparation: {}, nextTurnContextTiming: "commit" },
      acceptedAgentMessage: false, acceptedBeforeCompletion: false,
      records: [{ id: id + "-r1", role: "primary", ownerActionId: id, message: { role: "user", content } }],
    },
  }
}

const snapshot = (...actions: Frame[]) => ({ snapshot: { formatVersion: 1, actions } })
const userInputs = (call: Frame) => call.input.filter((row: Frame) => row.role === "user").map((row: Frame) => row.content)

test("restore_actions replaces parked lanes together and resumes the original text and images once", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    const { activeSessionId } = (await c.request("get_state")).data
    await c.request("abort")
    await c.request("steer", { message: "old steer" })
    await c.request("follow_up", { message: "old follow" })
    const other = { ...image, data: "R0lGODdh" }
    const request = snapshot(
      turn("f1", "later", "when_run_idle", [other]),
      turn("s1", "first", "next_turn_boundary", [image]),
      turn("f2", "last"),
    )
    const result = await c.request("restore_actions", { activeSessionId, replace: true, ...request })
    expect(result.data).toEqual({ restored: 3 })
    const actions = { queuedCount: 3, steering: ["first"], followUps: ["later", "last"], queuedInputSuspended: true }
    expect(result.seen.filter(row => row.type === "session_action_update").map(row => row.actions)).toEqual([actions])
    expect((await c.request("get_state")).data.sessionActions).toEqual(actions)
    expect((await c.request("get_queue")).data).toEqual({ steering: ["first"], followUp: ["later", "last"] })
    expect(calls).toHaveLength(0)
    await c.request("resume_queue")
    await c.request("wait_for_idle", { timeoutMs: 10_000 })
    expect(userInputs(calls.at(-1)!)).toEqual([
      [{ type: "input_text", text: "first" }, { type: "input_image", image_url: "data:image/gif;base64," + image.data }],
      [{ type: "input_text", text: "later" }, { type: "input_image", image_url: "data:image/gif;base64," + other.data }],
      "last",
    ])
    expect((await c.request("get_state")).data.sessionActions).toEqual({ queuedCount: 0, steering: [], followUps: [] })
    await c.request("resume_queue", {}, false)
  })
}, 45_000)

test("restore_actions validates the last row before replacing either lane or losing an attachment", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    await c.request("abort")
    await c.request("steer", { message: "keep", images: [image] })
    await c.request("follow_up", { message: "also keep" })
    const original = (await c.request("get_state")).data.sessionActions
    const good = turn("s", "candidate", "next_turn_boundary")
    const row = turn("f", "second")
    const bad = (fields: Frame) => snapshot(good, { ...row, payload: { ...row.payload, ...fields } })
    const failures: [Frame, RegExp][] = [
      [{}, /requires a snapshot/],
      [{ snapshot: { formatVersion: 2, actions: [] } }, /Unsupported session action recovery format version: 2/],
      [{ snapshot: { formatVersion: 1 } }, /actions array/],
      [{ activeSessionId: "other", ...snapshot(good) }, /session/i],
      [snapshot(good, { ...row, id: "" }), /action id/],
      [snapshot(good, { ...row, id: "s" }), /Duplicate session action id: s/],
      [snapshot(good, { ...row, delivery: "unknown" }), /delivery/],
      [bad({ records: [{ ownerActionId: "s" }] }), /invalid delivery correlation/],
      [bad({ records: [{ ownerActionId: "f", message: { role: "user", content: "other" } }] }), /records/],
      [bad({ records: {} }), /records/],
      [bad({ kind: "custom" }), /turn/],
      [bad({ attachments: [{ type: "file" }] }), /attachments/],
      [bad({ text: "   " }), /empty/],
      [bad({ images: [image, { ...image, data: "bad!" }] }), /image/],
      [bad({ images: [image, { ...image, mimeType: "video/mp4" }] }), /image/],
      [bad({ preview: 2 }), /preview/],
      [bad({ queueVisible: "false" }), /queued user turn/],
      [bad({ acceptedBeforeCompletion: true }), /queued user turn/],
      [bad({ executionPolicy: { nextTurnContextTiming: "unsupported" } }), /queued user turn/],
      [snapshot(good, { ...row, agentMessageId: "unknown" }), /queued user turn/],
      [snapshot(good, { ...row, priority: "invalid" }), /queued user turn/],
    ]
    for (const customType of ["rlm_child_terminal_notice", "rlm_child_failure", "inbox_notice", "heartbeat_prompt"]) {
      failures.push([bad({ customMessage: { customType } }), /customMessage/])
    }
    for (const queueKey of ["inbox:arrival", "inbox:reminder", ""]) {
      failures.push([snapshot(good, { ...row, queueKey }), /queueKey/])
    }
    for (const [fields, error] of failures) {
      const result = await c.request("restore_actions", fields, false)
      expect(result.frame.error).toMatch(error)
      expect(result.seen.some(row => row.type === "session_action_update")).toBeFalse()
      expect((await c.request("get_state")).data.sessionActions).toEqual(original)
    }
    expect(calls).toHaveLength(0)
    await c.request("resume_queue")
    await c.request("wait_for_idle", { timeoutMs: 10_000 })
    expect(userInputs(calls.at(-1)!)).toEqual([
      [{ type: "input_text", text: "keep" }, { type: "input_image", image_url: "data:image/gif;base64," + image.data }],
      "also keep",
    ])
  })
}, 45_000)

test("restore_actions wakes idle input, refuses live replacement and accepts an empty parked snapshot", async () => {
  await isolated(async ({ connect, calls, release }) => {
    const c = connect(daemon)
    c.send({
      type: "command", id: "recover", protocol: { name: "prime-agent.daemon", version: 7 },
      command: { type: "restore_actions", ...snapshot({ id: "a", delivery: "when_run_idle", payload: { kind: "turn", text: "wait" } }) },
    })
    expect((await c.until("response", "recover")).frame).toMatchObject({ command: "restore_actions", success: true, data: { restored: 1 } })
    await c.until("message_update")
    await c.request("follow_up", { message: "still queued" })
    await c.request("restore_actions", snapshot(turn("b", "replacement")), false)
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: ["still queued"] })
    release()
    await c.request("wait_for_idle", { timeoutMs: 10_000 })
    expect(userInputs(calls.at(-1)!)).toEqual(["wait", "still queued"])
    await c.request("abort")
    await c.request("follow_up", { message: "remove" })
    expect((await c.request("restore_actions", { ...snapshot(), replace: true })).data).toEqual({ restored: 0 })
    expect((await c.request("get_state")).data.sessionActions).toEqual({
      queuedCount: 0, steering: [], followUps: [], queuedInputSuspended: true,
    })
  })
}, 45_000)

test("restore_actions leaves a suspended native checkpoint and the local suffix intact", async () => {
  await isolated(async ({ connect, home, env, ws }) => {
    const first = connect(daemon)
    await first.request("prompt_and_wait", { message: "create journal" })
    const id = (await first.request("get_state")).data.activeSessionId
    expect(await first.end()).toBe(0)
    const stop = Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env })
    expect(await stop.exited).toBe(0)
    const dir = join(home, "session-artifacts", id)
    mkdirSync(dir, { recursive: true })
    const path = join(dir, "queued-prompts.json")
    const original = JSON.stringify([{ lane: "steering", index: 0, text: "native" }])
    writeFileSync(path, original)
    const c = connect([...daemon, "--session", id])
    await c.request("follow_up", { message: "local" })
    const rejected = await c.request("restore_actions", snapshot(turn("f", "different")), false)
    expect(rejected.frame.error).toMatch(/native queue/)
    expect(readFileSync(path, "utf8")).toBe(original)
    expect((await c.request("get_state")).data.sessionActions).toEqual({
      queuedCount: 2, steering: ["native"], followUps: ["local"], queuedInputSuspended: true,
    })
  })
}, 45_000)

test("Prime restore appends labeled rows and ranks later user arrivals without sorting the restored order", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    const id = (await c.request("create")).data.sessionId
    await c.request("abort")
    await c.request("follow_up", { message: "existing" })
    const labeled = turn("second", "actual prompt")
    const batch = snapshot(
      { ...labeled, priority: "pinned", payload: { ...labeled.payload, preview: "Review task" } },
      { ...turn("later", "background prompt"), priority: "background" },
    )
    expect((await c.request("restore_actions", batch)).data.restored).toBe(2)
    expect((await c.request("restore_actions", snapshot())).data.restored).toBe(0)
    await c.end()
    const next = connect([...daemon, "--session", id])
    await next.request("follow_up", { message: "new human" })
    expect((await next.request("get_queue")).data.followUp).toEqual(["existing", "Review task", "new human", "background prompt"])
    await next.request("resume_queue")
    await next.request("wait_for_idle", { timeoutMs: 15000 })
    expect(userInputs(calls.at(-1)!)).toEqual(["existing", "actual prompt", "new human", "background prompt"])
  })
}, 35_000)

test("abort_and_send_queued batches the current steering lane once and keeps later follow-ups separate", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    await c.request("abort")
    for (const message of ["one", "two"]) await c.request("steer", { message })
    await c.request("follow_up", { message: "after" })
    await c.request("abort_and_send_queued")
    await c.request("wait_for_idle", { timeoutMs: 15000 })
    expect(calls).toHaveLength(2)
    expect(userInputs(calls[1]!)).toEqual(["one\ntwo", "after"])
    await c.request("abort")
    for (const message of ["three", "four"]) await c.request("steer", { message })
    await c.request("resume_queue")
    await c.request("wait_for_idle", { timeoutMs: 15000 })
    expect(userInputs(calls.at(-1)!).slice(-2)).toEqual(["three", "four"])
  })
}, 35_000)

test("restored custom and direct turns survive reconnect, split a batch and keep their actual model content", async () => {
  await isolated(async ({ connect, calls, env, ws }) => {
    const c = connect(daemon)
    const id = (await c.request("create")).data.sessionId
    await c.request("abort")
    const message = { role: "custom", customType: "heartbeat_prompt", content: "check the build", display: false, details: { job: 3 } }
    const custom = {
      id: "tick", delivery: "when_run_idle", queueKey: "heartbeat:hb-1",
      payload: {
        kind: "turn", text: "fallback", preview: "Heartbeat prompt: build", customMessage: message,
        records: [{ ownerActionId: "tick", role: "primary", message }],
      },
    }
    for (const customType of ["inbox_notice", "rlm_child_terminal_notice", "rlm_child_failure"]) {
      const spoof = { ...custom, payload: { ...custom.payload, customMessage: { ...message, customType } } }
      expect((await c.request("restore_actions", snapshot(turn("extra", "never"), spoof), false)).frame.error).toMatch(/reserved/)
    }
    const direct = turn("direct", "direct")
    direct.payload.executionPolicy.nextTurnContextTiming = "preparation"
    const actions = snapshot(turn("one", "first"), custom, turn("two", "second"), direct, turn("three", "third"), turn("four", "fourth"))
    expect((await c.request("restore_actions", actions)).data.restored).toBe(6)
    await c.end()
    const next = connect([...daemon, "--session", id])
    expect((await next.request("get_queue")).data.followUp).toEqual(["first", "Heartbeat prompt: build", "second", "direct", "third", "fourth"])
    const edit = await next.request("mutate_queued_message", {
      lane: "followUp", index: 1, expectedText: "Heartbeat prompt: build", mutation: { type: "replace", text: "lost metadata" },
    })
    expect(edit.data.status).toBe("rejected")
    await next.request("set_follow_up_mode", { mode: "all" })
    await next.request("resume_queue")
    await next.request("wait_for_idle", { timeoutMs: 15000 })
    expect(calls.map(call => userInputs(call).at(-1))).toEqual(["first", "check the build", "second", "direct", "third\nfourth"])
    const rows: Frame[] = (await next.request("get_messages")).data.messages
    expect(rows.filter(m => m.role === "custom")).toEqual([{ ...message, timestamp: expect.any(Number) }])
    expect(JSON.stringify(rows)).not.toContain("fallback")
    await next.end()
    expect(await Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { env, cwd: ws }).exited).toBe(0)
    const after = connect([...daemon, "--session", id])
    await after.request("prompt_and_wait", { message: "after restart" })
    expect(userInputs(calls.at(-1)!)).toEqual(["first", "check the build", "second", "direct", "third\nfourth", "after restart"])
  })
}, 45_000)

test("abort withdraws invisible actions and keeps ordinary rows in front of a restored agent priority hint", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    await c.request("abort")
    const hidden = turn("a", "withdraw me", "next_turn_boundary")
    hidden.payload.queueVisible = false
    const background = { ...turn("b", "low priority", "next_turn_boundary"), source: "rpc", agentMessageId: "agentmsg_test" }
    await c.request("restore_actions", snapshot(hidden, background))
    expect((await c.request("get_queue")).data.steering).toEqual(["withdraw me", "low priority"])
    await c.request("abort")
    await c.request("steer", { message: "normal" })
    expect((await c.request("get_queue")).data.steering).toEqual(["normal", "low priority"])
    const again = turn("h", "also withdraw", "next_turn_boundary")
    again.payload.queueVisible = false
    await c.request("restore_actions", snapshot(again))
    await c.request("abort_and_send_queued")
    await c.request("wait_for_idle", { timeoutMs: 10000 })
    expect(userInputs(calls.at(-1)!)).toEqual(["normal\nlow priority"])
  })
}, 25_000)

test("a heartbeat pause withdraws restored keys in both lanes but preserves a user's edit after restart", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    const id = (await c.request("create")).data.sessionId
    const { heartbeat } = (await c.request("set_heartbeat", { schedule: "45m", prompt: "tick" })).data
    const queueKey = "heartbeat:" + heartbeat.id
    await c.request("abort")
    await c.request("restore_actions", snapshot(
      { ...turn("s", "steer", "next_turn_boundary"), queueKey },
      { ...turn("f", "follow"), queueKey },
      { ...turn("e", "edit"), queueKey },
    ))
    const lease = (await c.request("acquire_session_input_pause", { leaseKey: "edit" })).data
    expect((await c.request("mutate_queued_message", {
      lane: "followUp", index: 1, expectedText: "edit", mutation: { type: "replace", text: "keep" },
    })).data.status).toBe("applied")
    await c.request("abort")
    await c.request("release_session_input_pause", lease)
    await c.end()
    const next = connect([...daemon, "--session", id])
    expect((await next.request("get_queue")).data).toEqual({ steering: ["steer"], followUp: ["follow", "keep"] })
    await next.request("manage_heartbeat", { jobId: heartbeat.id, action: "pause" })
    expect((await next.request("get_queue")).data).toEqual({ steering: [], followUp: ["keep"] })
    await next.request("resume_queue")
    await next.request("wait_for_idle", { timeoutMs: 10000 })
    expect(userInputs(calls.at(-1)!)).toEqual(["keep"])
  })
}, 25_000)
