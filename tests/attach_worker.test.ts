import { expect, test } from "bun:test"
import { isolated } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("an overlapping reconnect keeps one client until both tokens have detached", async () => {
  await isolated(async ({ connect }) => {
    const c = connect(daemon)
    const clientId = "same"
    const a = { clientId, connectionToken: "first" }
    const b = { clientId, connectionToken: "second" }
    const { data } = await c.request("attach", a)
    expect(data.state).toMatchObject({ id: data.activeSessionId, lifecycle: "draft", activity: "idle", attachedClients: 1 })
    await c.request("attach", a)
    await c.request("attach", b)
    await c.request("detach", a)
    expect((await c.request("create")).data.attachedClients).toBe(1)
    await c.request("detach", b)
    expect((await c.request("create")).data.attachedClients).toBe(0)
  })
}, 35_000)

test("an observer can reattach while a turn runs and disconnect without cancelling its owner", async () => {
  await isolated(async ({ connect, release, calls }) => {
    const owner = connect(daemon)
    const { sessionId } = (await owner.request("create", { name: "owner", subagentEffort: "low" })).data
    await owner.request("prompt", { message: "wait" })
    await owner.until("message_update")
    const observer = connect(daemon)
    const { data } = await observer.request("attach", { activeSessionId: sessionId })
    expect(data.snapshot.summary).toMatchObject({ isStreaming: true, lifecycle: "live", activity: "working", subagentEffort: "low" })
    expect(await observer.end()).toBe(0)
    expect((await owner.request("get_state")).data.isStreaming).toBeTrue()
    release()
    expect((await owner.until("agent_end")).frame.aborted).toBeUndefined()
    expect(calls).toHaveLength(1)
  })
}, 35_000)

test("an already attached observer sees a turn started by another client", async () => {
  await isolated(async ({ connect, calls }) => {
    const owner = connect(daemon)
    const { sessionId } = (await owner.request("create")).data
    const viewer = connect(daemon)
    await viewer.request("attach", { activeSessionId: sessionId })
    await owner.request("prompt_and_wait", { message: "from owner" })
    const { frame } = await viewer.until("agent_end")
    expect(frame.messages.map((m: {role: string}) => m.role)).toEqual(["user", "assistant"])
    expect((await viewer.request("attach")).data.state.isStreaming).toBeFalse()
    expect(calls).toHaveLength(1)
  })
}, 35_000)
