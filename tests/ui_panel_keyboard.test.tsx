/** @jsxImportSource @opentui/react */
import { testRender } from "@opentui/react/test-utils"
import { expect, spyOn, test } from "bun:test"
import { act } from "react"
import { DaemonClient } from "../src/client/daemon-client"
import { App } from "../src/index"

async function renderApp() {
  let client!: DaemonClient
  const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
    client = this
    client["setState"]("connected")
  })
  const send = spyOn(DaemonClient.prototype, "send").mockImplementation(() => {})
  const setup = await testRender(<App />, { width: 100, height: 30 })
  const keys = setup.mockInput
  async function input(action: () => void | Promise<void>) {
    await act(async () => { await action() })
    await setup.renderOnce()
  }
  await setup.renderOnce()
  return {
    keys, send, input, render: setup.renderOnce, frame: setup.captureCharFrame,
    emit(type: string, payload: Record<string, unknown>) {
      act(() => client["dispatchEvent"]({ type, payload, seq: 1, session_id: null }))
    },
    async open(command: string) {
      await input(() => keys.typeText(command))
      await input(() => keys.pressEnter())
    },
    async escape() {
      await input(async () => {
        keys.pressEscape()
        await Bun.sleep(60) // Allow the terminal to distinguish a lone Esc from a key sequence.
      })
    },
    close() {
      act(() => setup.renderer.destroy())
      send.mockRestore()
      connect.mockRestore()
    },
  }
}

test("/tasks only kills the highlighted active task on k", async () => {
  const app = await renderApp()
  const { keys, input, send } = app
  const kills = () => send.mock.calls.filter(([type]) => type === "bg.kill")
  try {
    app.emit("bg.task_update", { tasks: ["running", "queued", "done"].map(status => ({
      id: status, name: `${status}-task`, kind: "shell", status, cmd: "pwd", elapsed_ms: 1000,
    })) })
    await app.open("/tasks")
    expect(app.frame()).toContain("running-task")
    await input(() => keys.pressEnter())
    await input(() => keys.pressKey("LINEFEED"))
    await input(() => keys.pressKey("k", { ctrl: true }))
    expect(kills()).toEqual([])
    await input(() => keys.pressKey("k"))
    await input(() => keys.pressArrow("down"))
    await input(() => keys.pressKey("k"))
    await input(() => keys.pressArrow("down"))
    await input(() => keys.pressKey("k"))
    expect(kills()).toEqual([["bg.kill", { task_id: "running" }], ["bg.kill", { task_id: "queued" }]])
    await app.escape()
    await input(() => keys.typeText("draft"))
    expect(app.frame()).toContain("❯ draft")
  } finally {
    app.close()
  }
})

const nodes = ["First", "Second"].map(name => ({
  id: name, session_id: `session-${name}`, name, task: `Inspect ${name}`, status: "done", result: `Finished ${name}`,
}))

test("/rlm navigates to the selected child's details, scrolls its logs, and returns to the prompt", async () => {
  const app = await renderApp()
  const { keys, input } = app
  try {
    app.emit("rlm.tree_update", { nodes })
    for (let i = 0; i < 32; i++) app.emit("rlm.child_event", { session_id: "session-Second", line: `Child log ${i}` })
    await app.open("/rlm")
    expect(app.frame()).toContain("RLM Subagents")
    await input(() => keys.pressArrow("down"))
    await input(() => keys.pressEnter())
    expect(app.frame()).toContain("Subagent: Second")
    expect(app.frame()).toContain("Child log 0")
    expect(app.frame()).not.toContain("result: Finished Second")
    app.emit("approval.request", { call_id: "details", kind: "ptc.exec", command: "print(1)" })
    await input(() => keys.pressKey("END"))
    await input(() => keys.pressEnter())
    expect(app.send.mock.calls).toContainEqual(["approval.resolve", { call_id: "details", decision: "allow", feedback: undefined }])
    app.emit("approval.resolved", { call_id: "details" })
    await app.render()
    expect(app.frame()).toContain("Child log 0")
    await input(() => keys.pressKey("END"))
    expect(app.frame()).toContain("result: Finished Second")
    await app.escape()
    expect(app.frame()).toContain("RLM Subagents")
    await input(() => keys.pressEnter())
    expect(app.frame()).toContain("Subagent: Second")
    await app.escape()
    await app.escape()
    await input(() => keys.typeText("draft"))
    expect(app.frame()).toContain("❯ draft")
  } finally {
    app.close()
  }
})

test("/rlm yields keys to an approval and MCP trust request, then resumes at the selected row", async () => {
  const app = await renderApp()
  const { keys, input, send } = app
  try {
    app.emit("rlm.tree_update", { nodes })
    await app.open("/rlm")
    await input(() => keys.pressArrow("down"))
    app.emit("approval.request", { call_id: "cell", kind: "ptc.exec", command: "print(1)" })
    app.emit("mcp.trust_request", { server: "docs", command: "docs" })
    await app.escape()
    await input(() => keys.typeText("k"))
    expect(app.frame()).toContain("k█")
    await app.escape()
    await input(() => keys.pressArrow("down"))
    await input(() => keys.pressEnter())
    expect(send.mock.calls).toContainEqual(["approval.resolve", { call_id: "cell", decision: "always", feedback: undefined }])
    expect(app.frame()).toContain("RLM Subagents")
    app.emit("approval.resolved", { call_id: "cell" })
    await input(() => keys.pressKey("k"))
    await input(() => keys.pressArrow("down"))
    await input(() => keys.pressEnter())
    expect(send.mock.calls).toContainEqual(["mcp.trust", { server: "docs", decision: "reject" }])
    expect(app.frame()).toContain("RLM Subagents")
    await input(() => keys.pressEnter())
    expect(app.frame()).toContain("Subagent: Second")
  } finally {
    app.close()
  }
})

test("Ctrl+B over RLM details gives /tasks the keyboard until Escape, including across approval", async () => {
  const app = await renderApp()
  const { keys, input, send } = app
  const kills = () => send.mock.calls.filter(([type]) => type === "bg.kill")
  try {
    app.emit("rlm.tree_update", { nodes })
    app.emit("bg.task_update", { tasks: [
      { id: "job", name: "Build", kind: "shell", status: "running", cmd: "make", elapsed_ms: 0 },
    ] })
    await app.open("/rlm")
    await input(() => keys.pressEnter())
    expect(app.frame()).toContain("Subagent: First")
    await input(() => keys.pressKey("b", { ctrl: true }))
    expect(app.frame()).toContain("后台任务 (Ctrl+B)")
    app.emit("approval.request", { call_id: "cell", kind: "ptc.exec", command: "print(1)" })
    await input(() => keys.pressKey("k"))
    await input(() => keys.pressEnter())
    expect(kills()).toEqual([])
    expect(send.mock.calls).toContainEqual(["approval.resolve", { call_id: "cell", decision: "allow", feedback: undefined }])
    app.emit("approval.resolved", { call_id: "cell" })
    await input(() => keys.pressKey("k"))
    expect(kills()).toEqual([["bg.kill", { task_id: "job" }]])
    await app.escape()
    expect(app.frame()).not.toContain("后台任务 (Ctrl+B)")
    expect(app.frame()).toContain("Subagent: First")
    await app.escape()
    expect(app.frame()).toContain("RLM Subagents")
  } finally {
    app.close()
  }
})
