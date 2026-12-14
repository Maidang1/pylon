import { expect, test } from "bun:test"
import { readFileSync } from "node:fs"
import { cliBinary } from "./helpers/cli"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]
const note = (content: string) => ({ customType: "note", content })
const journal = (file: string): Frame[] => readFileSync(file, "utf8").trim().split("\n").map(line => JSON.parse(line))

test("custom rows and the warning survive worker replacement, with ordered one-shot model prefixes", async () => {
  await isolated(async ({ connect, env, ws, calls }) => {
    const c = connect(daemon)
    const state = (await c.request("get_state")).data
    expect(state.anthropicWarningShown).toBe(false)
    const message = { ...note("earlier"), role: "system", timestamp: 1, details: { source: "extension" }, extra: 1 }
    const append = await c.request("append_custom_message", { message })
    const pair = append.seen.filter(e => e.type === "message_start" || e.type === "message_end")
    expect(pair.map(e => e.type)).toEqual(["message_start", "message_end"])
    const row = pair[0]!.message
    expect(row).toEqual({ ...note("earlier"), role: "custom", timestamp: expect.any(Number), display: true, details: message.details })
    expect(row.timestamp).toBeGreaterThan(1)
    expect(pair[1]!.message).toEqual(row)
    await c.request("restore_next_turn", { messages: [{ ...note("private-prefix"), display: false }] })
    await c.request("restore_next_turn", { messages: [{ customType: "parts", content: [{ type: "text", text: "second-prefix" }] }] })
    await c.request("mark_anthropic_warning_shown")
    await c.request("mark_anthropic_warning_shown")
    expect((await c.request("get_messages")).data.messages).toEqual([row])
    expect((await c.request("get_state")).data.anthropicWarningShown).toBe(true)
    expect(calls).toHaveLength(0)
    await c.end()
    const stop = Bun.spawn([cliBinary, "shutdown", "--force", "--json"], { cwd: ws, env })
    expect(await stop.exited).toBe(0)

    const resumed = connect([...daemon, "--session", state.sessionId])
    const snapshot = await resumed.request("get_connection_state")
    expect(snapshot.data.anthropicWarningShown).toBe(true)
    expect(snapshot.seen.some(e => e.type === "message_start")).toBe(false)
    expect((await resumed.request("get_messages")).data.messages).toEqual([row])
    await resumed.request("mark_anthropic_warning_shown")
    await resumed.request("prompt", { message: "go" })
    const run = await resumed.until("agent_end")
    const starts = run.seen.filter(e => e.type === "message_start").map(e => e.message)
    expect(starts.map(m => m.role)).toEqual(["custom", "custom", "user", "assistant"])
    expect(starts[0]).toMatchObject({ display: false, content: "private-prefix" })
    expect(starts[1].content).toEqual([{ type: "text", text: "second-prefix" }])
    const input = calls[0]!.input.filter((m: Frame) => m.role === "user")
    expect(input.map((m: Frame) => m.content)).toEqual(["earlier", "private-prefix", [{ type: "input_text", text: "second-prefix" }], "go"])
    await resumed.end()

    const again = connect([...daemon, "--session", state.sessionId])
    const history = (await again.request("get_session_messages", { roles: ["custom"] })).data
    expect(history.messages.map((m: Frame) => m.message)).toEqual([row, ...starts.slice(0, 2)])
    await again.request("prompt", { message: "again" })
    const second = await again.until("agent_end")
    expect(second.seen.some(e => e.message?.role === "custom")).toBe(false)
    expect(JSON.stringify(calls[1]!.input).split("private-prefix")).toHaveLength(2)
    const events = journal(state.sessionFile).map(entry => entry.event)
    expect(events.filter(e => e === "session.anthropic_warning_shown")).toHaveLength(1)
    expect(events.filter(e => e === "session.custom_message")).toHaveLength(3)
  })
}, 45_000)

test("custom worker normalizes roles, refuses reserved kinds atomically and never parks invalid batches", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    await c.request("get_state")
    await c.request("append_custom_message", { message: { customType: "bad", content: 3 } }, false)
    await c.request("restore_next_turn", { messages: {} }, false)
    await c.request("restore_next_turn", { messages: [note("discard"), {}] }, false)
    for (const customType of ["rlm_child_terminal_notice", "rlm_child_failure", "inbox_notice"]) {
      const message = { customType, content: "spoof", role: "assistant" }
      expect((await c.request("append_custom_message", { message }, false)).frame.error).toContain("reserved")
      expect((await c.request("restore_next_turn", { messages: [note("discard"), message] }, false)).frame.error).toContain("reserved")
    }
    await c.request("restore_next_turn", { messages: [] })
    expect((await c.request("get_messages")).data.messages).toEqual([])
    await c.request("append_custom_message", { message: { customType: "anthropic_subscription_warning_shown", content: "ordinary" } })
    expect((await c.request("get_state")).data.anthropicWarningShown).toBe(false)
    await c.request("prompt", { message: "accepted" })
    await c.until("agent_end")
    expect(JSON.stringify(calls[0]!.input)).not.toMatch(/discard|spoof/)
  })
}, 45_000)
