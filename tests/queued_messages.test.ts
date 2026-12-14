import { expect, test } from "bun:test"
import { existsSync, statSync } from "node:fs"
import { join } from "node:path"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("native queue mutations survive restart, reject stale edits and resume only on request", async () => {
  await withSessionDaemon(async f => {
    const session_id = "queue-edits"
    const file = join(f.home, "session-artifacts", session_id, "queued-prompts.json")
    const list = async () => (await f.request("prompt.queue_list", {}, "prompt.queue_state")).payload
    const change = async (index: number, expectedText: string, mutation: Record<string, unknown>) =>
      (await f.request("prompt.queue_mutate", { lane: "followUp", index, expectedText, mutation }, "prompt.queue_result")).payload.status
    await f.snapshot("session.create", { session_id })
    await f.prompt("Ready")
    await f.request("prompt.submit", { text: "!import asyncio; await asyncio.sleep(8)" }, "turn.accepted")
    for (const text of ["one", "two", "discard"]) {
      expect((await f.request("prompt.queue", { text }, "prompt.received")).payload.delivery).toBe("queued")
    }
    expect(await change(1, "two", { type: "move", direction: -1 })).toBe("applied")
    expect(await change(0, "one", { type: "delete" })).toBe("rejected")
    expect(await change(0, "two", { type: "replace", text: "first now" })).toBe("applied")
    expect(await change(2, "discard", { type: "delete" })).toBe("applied")
    const items = [
      { lane: "followUp", index: 0, text: "first now" },
      { lane: "followUp", index: 1, text: "one" },
    ]
    expect(await list()).toEqual({ items, internal: 0, suspended: false })
    expect(statSync(file).mode & 0o777).toBe(0o600)
    await f.restart("SIGKILL")
    await f.snapshot("session.attach", { session_id })
    expect(await list()).toEqual({ items, internal: 0, suspended: true })
    expect(f.modelInputs.length).toBe(1)
    expect(await change(1, "one", { type: "replace", text: "last" })).toBe("applied")
    await Promise.all([f.waitForIdle(), f.request("prompt.queue_resume", {}, "prompt.queue_state")])
    expect(f.modelInputs.map(input => input.at(-1)?.content)).toEqual(["Ready", "first now", "last"])
    expect(await list()).toEqual({ items: [], internal: 0, suspended: false })
    expect(existsSync(file)).toBe(false)
    expect((await f.request("prompt.queue_resume", {}, "error")).payload.message).toContain("QueueNotSuspended")

    const gif = "data:image/gif;base64,R0lGODlh"
    await f.request("prompt.submit", { text: "!import asyncio; await asyncio.sleep(8)" }, "turn.accepted")
    await f.request("prompt.queue", {text: "look", images:[gif]}, "prompt.received")
    await f.restart("SIGKILL")
    await f.snapshot("session.attach", {session_id})
    expect((await list()).items).toEqual([{lane:"followUp", index:0, text:"look", images:[gif]}])
    expect(await change(0, "look", {type:"replace", text:"inspect"})).toBe("applied")
    await Promise.all([f.waitForIdle(15_000), f.request("prompt.queue_resume", {}, "prompt.queue_state")])
    expect(f.modelInputs.at(-1)?.at(-1)?.content).toEqual([
      {type:"input_text", text:"inspect"}, {type:"input_image", image_url:gif},
    ])
    expect(existsSync(file)).toBe(false)
  })
}, 30_000)
