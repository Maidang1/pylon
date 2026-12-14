import { expect, test } from "bun:test"
import { writeFileSync } from "node:fs"
import { join } from "node:path"
import { isolated } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("create wires prompt resources, delegation effort, completion gates and follow-up batching to the live root", async () => {
  await isolated(async ({ connect, calls, ws }) => {
    const c = connect(daemon)
    writeFileSync(join(ws, "sample.md"), "---\ndescription: Test prompt\n---\nhello")
    await c.request("create", { subagentEffort: "bad" }, false)
    await c.request("create", { appendSystemPrompt: ["never leak", 0] }, false)
    await c.request("create", { autonomous: { enabled: true, gates: { commands: [""] } } }, false)
    const result = await c.request("create", {
      systemPrompt: "BASE_INSTRUCTIONS", appendSystemPrompt: ["FIRST_NOTE", "LAST_NOTE"],
      promptTemplates: ["sample.md"], subagentEffort: "medium",
      autonomous: { enabled: true, maxTurns: 4, maxTokens: 4040, subagentKeepAliveMs: 0, gates: { commands: ["true"], maxRetries: 2 } },
    })
    expect(result.data.subagentEffort).toBe("medium")
    expect(JSON.stringify((await c.request("get_resource_snapshot")).data.prompts)).toContain("sample")
    await c.request("set_follow_up_mode", { mode: "invalid" }, false)
    await c.request("set_follow_up_mode", { mode: "all" })
    const pause = (await c.request("acquire_session_input_pause", { leaseKey: "group" })).data
    await c.request("follow_up", { message: "first" })
    await c.request("follow_up", { message: "second" })
    await c.request("release_session_input_pause", pause)
    const completion = (await c.request("wait_for_headless_completion")).data
    expect(completion).toMatchObject({ enabled: true, subagentKeepAliveMs: 0, reason: "gatePassed", limits: { maxTurns: 4, maxTokens: 4040 },
      gates: { commands: ["true"], maxRetries: 2 } })
    expect(calls).toHaveLength(1)
    expect(calls[0]!.input.at(-1).content).toEqual("first\nsecond")
    expect(calls[0]!.instructions).toMatch(/BASE_INSTRUCTIONS[\s\S]*FIRST_NOTE[\s\S]*LAST_NOTE/)
    expect(calls[0]!.instructions).not.toContain("never leak")
  })
}, 35_000)

test("the configured continuation prompt is delivered once before the autonomous limit", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    await c.request("create", { autonomous: { enabled: true, maxContinuations: 1, continuationPrompt: "  CHECK_THE_SUMMARY  " } })
    await c.request("prompt", { message: "start" })
    await c.until("agent_end")
    expect(calls).toHaveLength(2)
    expect(calls[1]!.input.at(-1).content).toBe("[autonomous-continuation]\n\nCHECK_THE_SUMMARY")
    expect((await c.request("wait_for_headless_completion")).data).toMatchObject({ reason: "maxContinuations", continuationsUsed: 1 })
  })
}, 35_000)
