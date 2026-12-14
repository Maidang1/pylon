import { expect, test } from "bun:test"
import { isolated } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]
const acquire = "acquire_session_input_pause"
const resume = "release_session_input_pause"
const cancel = "cancel_prompt_admission"

test("input pause is leased to one controller and releasing the last hold runs its queue once", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    await c.request(acquire, {}, false)
    const options = {clientId: "operator", leaseKey: "edit"}
    const first = (await c.request(acquire, options)).data
    expect(first.pauseId).toBeTruthy()
    expect((await c.request(acquire, options)).data).toEqual(first)
    const envelope = {protocol: {name: "prime-agent.daemon", version: 7}, clientId: "peer"}
    c.send({type: "command", id: "acquire", ...envelope, command: {type: acquire, leaseKey: "edit"}})
    const second = (await c.until("response", "acquire")).frame.data
    expect(second.pauseId).not.toBe(first.pauseId)
    await c.request("prompt_and_wait", {message: "not queued"}, false)
    await c.request("prompt", {message: "drop me", admissionId: "a"})
    await c.request("follow_up", {message: "deliver", admissionId: "b"})
    await c.request("follow_up", {message: "duplicate", admissionId: "b"}, false)
    await c.request("resume_queue", {}, false)
    expect((await c.request("get_state")).data.sessionActions).toMatchObject({
      queuedInputSuspended: true, steering: ["drop me"], followUps: ["deliver"],
    })
    expect((await c.request(cancel, {admissionId: "a"})).data.status).toBe("owned")
    expect((await c.request(cancel, {admissionId: "a", cancelOwned: true})).data.status).toBe("owned")
    expect((await c.request(cancel, {admissionId: "a"})).data.status).toBe("unknown")
    await c.request(resume, {...first, clientId: "peer"}, false)
    await c.request(resume, {...first, clientId: options.clientId})
    await c.request(resume, {...first, clientId: options.clientId})
    expect((await c.request("wait_for_idle", { timeoutMs: 0 })).data).toBeUndefined()
    expect(calls).toHaveLength(0)
    c.send({type: "command", id: "release", ...envelope, command: {type: resume, ...second}})
    expect((await c.until("response", "release")).frame.success).toBeTrue()
    expect((await c.request("wait_for_idle", {timeoutMs: 10000})).data).toBeUndefined()
    expect(calls).toHaveLength(1)
    expect(calls[0]?.input.at(-1).content).toBe("deliver")
    expect((await c.request(cancel, {admissionId: "b", cancelOwned: true})).data.status).toBe("unknown")
  })
}, 35_000)

test("an admission ID only interrupts its owning turn and an explicit abort stays parked after release", async () => {
  await isolated(async ({ connect, calls, release }) => {
    const c = connect(daemon)
    await c.request("prompt", {message: "wait", admissionId: "live"})
    await c.until("message_update")
    const pause = (await c.request(acquire, {leaseKey: "hold"})).data
    await c.request("steer", {message: "continue"})
    expect((await c.request(cancel, {admissionId: "unrelated", cancelOwned: true})).data.status).toBe("unknown")
    expect((await c.request("get_state")).data.isStreaming).toBeTrue()
    expect((await c.request(cancel, {admissionId: "live", cancelOwned: true})).data.status).toBe("owned")
    await c.request("wait_for_idle")
    await c.request(resume, pause)
    expect((await c.request("get_state")).data.sessionActions).toMatchObject({ queuedInputSuspended: true, steering: ["continue"] })
    expect(calls).toHaveLength(1)
    release()
    await c.request("resume_queue")
    await c.request("wait_for_idle")
    expect(calls.at(-1)?.input.at(-1).content).toBe("continue")
  })
}, 35_000)

test("retiring a running durable goal pauses it and keeps its objective", async () => {
  await isolated(async ({ connect, release }) => {
    const c = connect(daemon)
    const session_id = (await c.request("get_state")).data.sessionId
    await c.request("retire_continuations")
    const owner = connect(["rpc"])
    owner.send({type: "session.attach", payload: {session_id}})
    await owner.until("session.snapshot")
    owner.send({type: "goal.set", payload: {objective: "HOLD-ACTIVE-GOAL", max_turns: 3}})
    await owner.until("llm.text_delta")
    await c.request("retire_continuations")
    release()
    await c.request("retire_continuations")
    expect((await c.request("get_state")).data.goal).toMatchObject({ active: false, objective: "HOLD-ACTIVE-GOAL", status: "paused" })
    owner.send({type: "long_tasks.get", payload: { request_id: "verify" }})
    expect((await owner.until("long_tasks.result")).frame.payload.state.goal.status).toBe("paused")
  })
}, 35_000)

test("retiring continuations does not stop an unrelated ordinary turn", async () => {
  await isolated(async ({ connect, release, calls }) => {
    const c = connect(daemon)
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    await c.request("retire_continuations")
    expect((await c.request("get_state")).data.isStreaming).toBeTrue()
    release()
    expect((await c.until("agent_end")).frame.aborted).toBeUndefined()
    expect(calls).toHaveLength(1)
  })
}, 35_000)
