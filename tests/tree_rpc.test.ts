import { expect, test } from "bun:test"
import { isolated, type Frame } from "./fixtures/prime-rpc"

const daemon = ["rpc", "--prime", "--daemon"]

test("Prime daemon tree keeps fork IDs, labels and full prompts across edits and branch switches", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    const { sessionId } = (await c.request("get_state")).data
    const tree = async () => (await c.request("get_session_tree", { activeSessionId: sessionId })).data
    const history = async () => (await c.request("get_messages")).data.messages.map((m: Frame) => m.content[0].text)
    const prompt = async (message: string) => {
      await c.request("prompt", { message })
      await c.until("agent_end")
    }
    const original = "second question\n" + "完整内容".repeat(120)
    await prompt("first question")
    await prompt(original)
    const { flatNodes, leafId } = await tree()
    const entries = flatNodes.map((n: Frame) => n.entry)
    const [first, answer, second, oldAnswer] = entries.filter((e: Frame) => e.type === "message")
    expect(first.message).toMatchObject({ role: "user", content: "first question" })
    expect(answer.message).toMatchObject({ role: "assistant", content: "mock reply" })
    expect(second.message.content).toBe(original)
    expect(entries.every((e: Frame) => typeof e.id === "string" && Number.isFinite(Date.parse(e.timestamp)) &&
      (e.parentId === null || entries.some((p: Frame) => p.id === e.parentId)))).toBeTrue()
    expect(entries.some((e: Frame) => e.id === leafId)).toBeTrue()
    expect((await c.request("get_user_messages_for_forking")).data.messages).toEqual([
      { entryId: first.id, text: "first question" }, { entryId: second.id, text: original },
    ])
    expect((await c.request("navigate_tree", { targetId: leafId })).data).toEqual({ cancelled: false })
    expect((await c.request("set_session_entry_label", { entryId: first.id, label: "  基线  " })).frame).not.toHaveProperty("data")
    expect((await tree()).leafId).toBe(leafId)
    expect((await c.request("navigate_tree", { targetId: second.id, label: "old", summarize: false })).data)
      .toEqual({ cancelled: false, editorText: original })
    expect(await history()).toEqual(["first question", "mock reply"])
    await prompt("new branch")
    expect(calls.at(-1)!.input.map((item: Frame) => item.content)).not.toContain(original)
    expect((await c.request("get_user_messages_for_forking")).data.messages.map((m: Frame) => m.text))
      .toEqual(["first question", original, "new branch"])
    expect((await c.request("navigate_tree", { targetId: oldAnswer.id })).data).toEqual({ cancelled: false })
    expect(await history()).toEqual(["first question", "mock reply", original, "mock reply"])
    await c.request("navigate_tree", { targetId: answer.id })
    expect(await history()).toEqual(["first question", "mock reply"])
    expect((await c.request("get_state")).data).toMatchObject({ sessionId, messageCount: 2 })
    expect(await c.end()).toBe(0)

    const resumed = connect([...daemon, "--session", sessionId])
    const node = async (id: string) => (await resumed.request("get_session_tree")).data.flatNodes.find((n: Frame) => n.entry.id === id)
    expect((await node(first.id)).label).toBe("基线")
    const inactive = await node(second.id)
    expect(inactive.label).toBe("old")
    expect(Date.parse(inactive.labelTimestamp)).toBeGreaterThan(0)
    await resumed.request("set_session_entry_label", { entryId: second.id, label: null })
    expect(await node(second.id)).not.toHaveProperty("label")
    await resumed.request("set_session_entry_label", { entryId: first.id })
    expect(await node(first.id)).not.toHaveProperty("labelTimestamp")
    await resumed.request("fork", { entryId: second.id })
    expect((await resumed.request("get_state")).data.sessionId).not.toBe(sessionId)
  })
}, 30_000)

test("Prime daemon rejects invalid targets and malformed summaries without modifying the branch", async () => {
  await isolated(async ({ connect, calls }) => {
    const c = connect(daemon)
    c.send({ type: "command", id: "outer", protocol: { name: "prime-agent.daemon", version: 7 },
      command: { type: "get_session_tree", id: "inner" } })
    expect(await c.next()).toMatchObject({ command: "get_session_tree", id: "outer", success: true, data: { leafId: null } })
    await c.request("prompt", { message: "keep me" })
    await c.until("agent_end")
    const before = (await c.request("get_session_tree")).data
    const targetId = before.flatNodes.find((n: Frame) => n.entry.message?.role === "user").entry.id
    for (const options of [{ summarize: "yes" }, { customInstructions: "brief" }, { replaceInstructions: true }]) {
      await c.request("navigate_tree", { targetId, ...options }, false)
    }
    await c.request("abort_branch_summary")
    await c.request("navigate_tree", { targetId, label: "bad\nlabel" }, false)
    await c.request("navigate_tree", { targetId: "9999999" }, false)
    expect((await c.request("navigate_tree", { targetId: "missing" }, false)).frame.error).toBe("Entry missing not found")
    await c.request("set_session_entry_label", { entryId: "9999999", label: "missing" }, false)
    await c.request("set_session_entry_label", { entryId: targetId, label: 1 }, false)
    await c.request("get_session_tree", { activeSessionId: "other" }, false)
    expect((await c.request("get_session_tree")).data).toEqual(before)
    expect(calls).toHaveLength(1)
    const stdio = connect(["rpc", "--prime"])
    await stdio.request("get_session_tree", {}, false)
  })
}, 30_000)

test("Prime branch summaries can be cancelled from the same pipe and commit a labelled summary only on success", async () => {
  await isolated(async ({ connect, calls, release }) => {
    const c = connect(daemon)
    for (const message of ["first topic", "detour"]) {
      await c.request("prompt", { message })
      await c.until("agent_end")
    }
    const tree = async () => (await c.request("get_session_tree")).data
    const before = await tree()
    const targetId = before.flatNodes.find((row: Frame) => row.entry.message?.content === "detour").entry.id
    const options = { targetId, summarize:true, replaceInstructions:true, label:"detour label" }
    c.send({ type:"navigate_tree", id:"slow", ...options, customInstructions:"HOLD-BRANCH" })
    const start = Date.now()
    while (calls.length < 3 && Date.now() - start < 5000) await Bun.sleep(10)
    expect(JSON.stringify(calls[2]?.input)).toContain("HOLD-BRANCH")
    expect((await c.request("get_state")).data.messageCount).toBe(4)
    expect((await c.request("get_messages")).data.messages).toHaveLength(4)
    const paged = await c.request("get_messages", { page: { from: "end", limit: 1 } }, false)
    expect(paged.frame.error).toContain("Wait for navigation")
    await c.request("new_session", {}, false)
    await c.request("abort_branch_summary")
    expect((await c.until("response", "slow")).frame).toMatchObject({
      command:"navigate_tree", success:true, data:{ cancelled:true, aborted:true },
    })
    release()
    expect(await tree()).toEqual(before)
    await c.request("navigate_tree", { ...options, customInstructions:"  " }, false)
    expect(await tree()).toEqual(before)
    const moved = await c.request("navigate_tree", { ...options, customInstructions:"retain the reason for the detour" })
    expect(moved.data).toMatchObject({ cancelled:false, editorText:"detour", summaryEntry:{ type:"branch_summary" } })
    expect(moved.data.summaryEntry.summary).toContain("mock reply")
    const after = await tree()
    expect(after.flatNodes.find((n: Frame) => n.entry.id === targetId).label).toBe("detour label")
    expect(after.flatNodes.map((n: Frame) => n.entry)).toContainEqual(moved.data.summaryEntry)
    expect(JSON.stringify(calls.at(-1)?.input)).toContain("retain the reason for the detour")
    await c.request("prompt", {message:"continue"})
    await c.until("agent_end")
    expect(JSON.stringify(calls.at(-1)?.input)).toContain("Summary of that exploration:")
  })
}, 30_000)

test("Prime daemon refuses a move during generation and can edit back to the first prompt", async () => {
  await isolated(async ({ connect, release }) => {
    const c = connect(daemon)
    await c.request("prompt", { message: "first" })
    await c.until("agent_end")
    const tree = (await c.request("get_session_tree")).data
    const targetId = tree.flatNodes.find((n: Frame) => n.entry.message?.role === "user").entry.id
    await c.request("prompt", { message: "wait" })
    await c.until("message_update")
    try {
      const busy = await c.request("navigate_tree", { targetId, label: "ignored" }, false)
      expect(busy.frame.error).toContain("active operation")
    } finally {
      release()
    }
    await c.until("agent_end")
    expect((await c.request("navigate_tree", { targetId })).data).toEqual({ cancelled: false, editorText: "first" })
    expect((await c.request("get_messages")).data.messages).toEqual([])
    expect((await c.request("get_last_assistant_text")).data.text).toBeNull()
    const after = (await c.request("get_session_tree")).data
    expect(after.flatNodes.find((n: Frame) => n.entry.id === targetId)).not.toHaveProperty("label")
    expect((await c.request("get_user_messages_for_forking")).data.messages.map((m: Frame) => m.text)).toEqual(["first", "wait"])
  })
}, 30_000)
