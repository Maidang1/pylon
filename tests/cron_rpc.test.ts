import { expect, test } from "bun:test"
import { isolated } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("RPC heartbeat cron schedules persist and retain their delivery mode on replacement", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    const { sessionId } = (await c.request("create")).data
    const expression = "15 9 * * 1"
    const { heartbeat } = (await c.request("set_heartbeat", {
      prompt: "check release", schedule: expression, deliveryMode: "follow_up",
    })).data
    expect(heartbeat).toMatchObject({ schedule: { kind: "cron", expression }, deliveryMode: "follow_up" })
    await c.request("update_heartbeat", { action: "pause" })
    await c.end()
    const again = connect([...daemon, "--session", sessionId])
    expect((await again.request("heartbeat_get")).data.heartbeat).toMatchObject({
      id: heartbeat.id, status: "paused", schedule: { kind: "cron", expression },
    })
    const daily = (await again.request("heartbeat_set", { prompt: "morning", schedule: "@daily" })).data
    expect(daily.heartbeat).toMatchObject({ schedule: { kind: "cron", expression: "0 0 * * *" }, deliveryMode: "follow_up" })
    await again.request("heartbeat_update", { action: "clear" })
    expect((await again.request("get_heartbeat")).data.heartbeat).toBeNull()
    expect(calls).toHaveLength(0)
  })
}, 35_000)
