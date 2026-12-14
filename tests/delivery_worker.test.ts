import { expect, test } from "bun:test"
import { existsSync, readFileSync } from "node:fs"
import { join } from "node:path"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]
const method = "worker_deliver_message"
const path = (home: string, id: string) => join(home, "session-artifacts", id, "inbox.json")
const inbox = (home: string, id: string): Frame[] => JSON.parse(readFileSync(path(home, id), "utf8"))

async function waitFor(check: () => boolean) {
  for (let i = 0; i < 400; i++) {
    if (check()) return
    await Bun.sleep(25)
  }
  expect(check()).toBeTrue()
}

test("worker delivery echoes the peer, persists a single ID and wakes with a notice only", async () => {
  await isolated(async ({ connect, home, calls }) => {
    const receiver = connect(daemon)
    const id = (await receiver.request("get_state")).data.activeSessionId
    await receiver.request("set_session_name", { name: "target" })
    const sender = { activeSessionId: "remote", sessionId: "file", sessionName: "A]:\n[B", parentSessionId: id, clientId: "c" }
    const message = "  !private payload  "
    receiver.send({ type: "command", id: "outer", protocol: { name: "prime-agent.daemon", version: 7 },
      command: { type: method, id: "inner", targetActiveSessionId: id, sender, message } })
    const { frame } = await receiver.until("response", "outer")
    expect(frame).toMatchObject({ command: method, success: true, data: {
      source: "agent_message", target: { sessionName: "target", activeSessionId: id, sessionId: id, runtimeKind: "top-level" },
      from: sender, message, deliveryMode: "steer", deliveryStatus: "delivered",
    } })
    expect(frame.data.id).toMatch(/^agentmsg_/)
    expect(Date.parse(frame.data.deliveredAt)).toBeGreaterThan(0)
    expect(frame.data).not.toHaveProperty("queuedAt")
    await waitFor(() => calls.length > 0 && !inbox(home, id)[0]?.wake)
    expect(JSON.stringify(calls[0]?.input)).toContain("rlm.inbox.read()")
    expect(JSON.stringify(calls)).not.toContain("private payload")
    expect(inbox(home, id)).toMatchObject([{
      id: frame.data.id, sender: sender.sessionName, sender_session_id: "file", message,
      text: "[agent-message from child:A B]\n\n" + message,
      meta: { id: frame.data.id, from: sender, relationship: "child" },
    }])
  })
}, 35_000)

test("worker delivery validates routing, admission and pause, and shares lanes with send_message", async () => {
  await isolated(async ({ connect, home, release }) => {
    const c = connect(daemon)
    const activeSessionId = (await c.request("get_state")).data.activeSessionId
    const peer = connect(daemon)
    const other = (await peer.request("get_state")).data.activeSessionId
    await c.request(method, { targetActiveSessionId: other, message: "wrong session" }, false)
    await c.request(method, { activeSessionId: other, message: "wrong attachment" }, false)
    for (const message of [" \n", null, "🙂".repeat(16385)]) await c.request(method, { message }, false)
    await c.request(method, { message: "invalid", sender: "fake" }, false)
    const lease = (await c.request("acquire_session_input_pause", { leaseKey: "editing" })).data
    expect((await c.request(method, { message: "idle" }, false)).frame.error).toContain("suspended")
    await c.request("release_session_input_pause", lease)
    expect(existsSync(path(home, activeSessionId))).toBeFalse()
    expect(existsSync(path(home, other))).toBeFalse()
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    const sender = { runtimeKind: "subagent", parentActiveSessionId: other, activeSessionId: "elsewhere" }
    const { data } = await c.request(method, { sender, message: "first", deliveryMode: "follow_up" })
    expect(data).toMatchObject({ deliveryStatus: "queued", deliveryMode: "follow_up", from: sender })
    expect(Date.parse(data.queuedAt)).toBeGreaterThan(0)
    expect(data).not.toHaveProperty("deliveredAt")
    await peer.request("agent_messages_pause", { activeSessionId })
    expect((await c.request(method, { message: "blocked" }, false)).frame.error).toBe("Agent messaging is paused")
    expect(inbox(home, activeSessionId)).toMatchObject([{ id: data.id, wake: "follow_up", text: "[agent-message from elsewhere]\n\nfirst" }])
    await peer.request("agent_messages_resume", { activeSessionId })
    const anonymous = await c.request(method, { message: "second", deliveryMode: "other" })
    expect(anonymous.data.deliveryMode).toBe("steer")
    expect(anonymous.data).not.toHaveProperty("from")
    const sent = await peer.request("send_message", { fromActiveSessionId: other, targetActiveSessionId: activeSessionId, message: " regular " })
    expect(sent.data).toMatchObject({ from: { activeSessionId: other }, message: "regular", deliveryStatus: "queued" })
    expect((await c.request("get_queue")).data).toEqual({ steering: [], followUp: [] })
    expect((await c.request("agent_messages_clear")).data).toEqual({ steering: ["second", "regular"], followUp: ["first"] })
    expect(inbox(home, activeSessionId)).toEqual([])
    release()
    await c.until("agent_end")
  })
}, 35_000)

test("worker inbox restores an unacknowledged wake after a daemon crash", async () => {
  await isolated(async ({ connect, env, ws, home, calls, release }) => {
    const proc = Bun.spawn([env.PYLON_DAEMON_BIN, "--home", home, "--socket", env.PYLON_SOCK,
      "--workspace", ws, "--python-script", env.PYLON_PYTHON_SCRIPT], {
      cwd: ws, env, stdin: "ignore", stdout: "ignore", stderr: "pipe",
    })
    let id: string
    let receipt: Frame
    try {
      await waitFor(() => existsSync(env.PYLON_SOCK + ".pid"))
      expect(Number(readFileSync(env.PYLON_SOCK + ".pid", "utf8"))).toBe(proc.pid)
      const c = connect(daemon)
      id = (await c.request("get_state")).data.activeSessionId
      await c.request("prompt", { message: "wait" })
      await c.until("message_update")
      receipt = (await c.request(method, { message: "survives", deliveryMode: "follow_up", sender: { clientId: "client" } })).data
      expect(inbox(home, id)[0]).toMatchObject({ id: receipt.id, sender: "client", wake: "follow_up" })
      proc.kill("SIGKILL")
      await proc.exited
      await c.proc.exited
    } finally {
      if (proc.exitCode === null && proc.signalCode === null) proc.kill("SIGKILL")
      await proc.exited
      release()
    }
    const recovered = connect([...daemon, "--session", id])
    await recovered.request("get_state")
    await waitFor(() => calls.length > 1 && !inbox(home, id)[0]?.wake)
    expect(JSON.stringify(calls.at(-1)?.input)).toContain("rlm.inbox.read()")
    expect(inbox(home, id)).toMatchObject([{ id: receipt.id, message: "survives", meta: { from: { clientId: "client" } } }])
    expect((await recovered.request("agent_messages_clear")).data.steering).toEqual(["survives"])
  })
}, 45_000)

test("a worker's first delivery selects an existing target without creating a draft", async () => {
  await isolated(async ({ connect, home }) => {
    const receiver = connect(daemon)
    const { sessionId } = (await receiver.request("create")).data
    const sender = connect(daemon)
    await sender.request(method, { targetActiveSessionId: "missing", message: "bad" }, false)
    const { data } = await sender.request(method, { targetActiveSessionId: sessionId, message: "picked" })
    expect(data.target.sessionId).toBe(sessionId)
    expect((await sender.request("get_state")).data.sessionId).toBe(sessionId)
    expect(inbox(home, sessionId).map(row => row.id)).toEqual([data.id])
  })
}, 35_000)
