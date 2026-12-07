/** @jsxImportSource @opentui/react */
import type { TextareaRenderable } from "@opentui/core"
import { testRender } from "@opentui/react/test-utils"
import { expect, spyOn, test } from "bun:test"
import { act } from "react"
import { DaemonClient } from "../src/client/daemon-client"
import { App } from "../src/index"

async function renderApp() {
  let client!: DaemonClient
  let seq = 0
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
    promptText: () => (setup.renderer.currentFocusedRenderable as TextareaRenderable).plainText,
    emit(type: string, payload: Record<string, unknown>) {
      act(() => client["dispatchEvent"]({ type, payload, seq: ++seq, session_id: null }))
    },
    async clickText(text: string, button: 0 | 2 = 0) {
      const rows = setup.captureCharFrame().split("\n")
      const y = rows.findIndex(row => row.includes(text))
      expect(y).toBeGreaterThanOrEqual(0)
      const row = rows[y]!
      const x = Bun.stringWidth(row.slice(0, row.indexOf(text)))
      await input(() => setup.mockMouse.click(x, y, button))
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

test("prompt arrows browse this session's inputs and restore the draft", async () => {
  const app = await renderApp()
  const { keys, input } = app
  try {
    app.emit("user.message", { text: "first question" })
    app.emit("user.message", { text: "second question" })
    await input(() => keys.typeText("unfinished draft"))
    await input(() => keys.pressArrow("up"))
    expect(app.promptText()).toBe("second question")
    await input(() => keys.pressArrow("up"))
    expect(app.promptText()).toBe("first question")
    await input(() => keys.pressArrow("down"))
    expect(app.promptText()).toBe("second question")
    await input(() => keys.pressArrow("down"))
    expect(app.promptText()).toBe("unfinished draft")
  } finally {
    app.close()
  }
})

test.each([
  ["multiline", "first line\nlast line"],
  ["soft-wrapped", "字".repeat(70)],
])("%s prompt arrows move between rows before browsing history", async (_kind, twoRows) => {
  const app = await renderApp()
  const { keys, input } = app
  try {
    app.emit("user.message", { text: "oldest" })
    app.emit("user.message", { text: twoRows })
    await input(() => keys.pressArrow("up"))
    await input(() => keys.pressArrow("up"))
    expect(app.promptText()).toBe(twoRows)
    await input(() => keys.pressArrow("up"))
    expect(app.promptText()).toBe("oldest")
    await input(() => keys.pressArrow("down"))
    await input(() => keys.pressArrow("up"))
    await input(() => keys.pressArrow("down"))
    expect(app.promptText()).toBe(twoRows)
    await input(() => keys.pressArrow("down"))
    expect(app.promptText()).toBe("")
  } finally {
    app.close()
  }
})

test("recalling a file mention keeps the arrows available for history", async () => {
  const app = await renderApp()
  try {
    app.emit("user.message", { text: "older input" })
    app.emit("user.message", { text: "read @README.md" })
    await app.input(() => app.keys.pressArrow("up"))
    expect(app.promptText()).toBe("read @README.md")
    await app.input(() => app.keys.pressArrow("up"))
    expect(app.promptText()).toBe("older input")
  } finally {
    app.close()
  }
})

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

test("/skills clicks open the chosen row and share detail selection with the keyboard", async () => {
  const app = await renderApp()
  try {
    const skills = ["first", "second"].map(name => ({
      name, description: `${name} description`, source: "project", valid: true,
      visibility: "auto", path: `/${name}/SKILL.md`, body: `${name} body`, ignored_fields: [],
    }))
    app.emit("skills.state", { skills })
    await app.open("/skills")
    const callsBeforeClicks = app.send.mock.calls.length
    await app.clickText("second description", 2)
    expect(app.frame()).not.toContain("second body")
    await app.clickText("second description")
    expect(app.frame()).toContain("second body")
    await app.clickText("first description")
    expect(app.frame()).toContain("first body")
    expect(app.frame()).not.toContain("second body")
    await app.clickText("first description")
    expect(app.frame()).not.toContain("first body")
    await app.clickText("Skills (/skills")
    expect(app.frame()).toContain("first body")
    expect(app.send.mock.calls.length).toBe(callsBeforeClicks)
    await app.input(() => app.keys.pressKey("d"))
    expect(app.frame()).not.toContain("first body")
    await app.input(() => app.keys.pressEnter())
    expect(app.send.mock.calls.at(-1)).toEqual(["skills.set_visibility", {
      name: "first", visibility: "manual", scope: "session",
    }])
  } finally {
    app.close()
  }
})

test("/mcp clicks disclose the chosen server's tools and fold them from the header", async () => {
  const app = await renderApp()
  try {
    const servers = ["alpha", "beta"].map(name => ({
      name, source: "project", transport: "stdio", command: `serve-${name}`, status: "ready",
      tools_count: 1, tools: [{ name: `${name}_query`, read_only: true }],
    }))
    app.emit("mcp.state", { servers })
    await app.open("/mcp")
    const callsBeforeClicks = app.send.mock.calls.length
    await app.clickText("MCP Servers")
    expect(app.frame()).toContain("alpha_query")
    await app.clickText("serve-beta")
    expect(app.frame()).toContain("beta_query")
    expect(app.frame()).not.toContain("alpha_query")
    await app.clickText("Tools on beta")
    expect(app.frame()).not.toContain("beta_query")
    await app.input(() => app.keys.pressEnter())
    expect(app.frame()).toContain("beta_query")
    await app.clickText("serve-beta")
    expect(app.frame()).not.toContain("beta_query")
    expect(app.send.mock.calls.length).toBe(callsBeforeClicks)
  } finally {
    app.close()
  }
})

test.each([
  ["ptc.exec", "Python cell", 26],
  ["mcp.call", "MCP call", 16],
] as const)("%s preview and header clicks toggle full text and preserve the approval choice", async (kind, title, lineCount) => {
  const app = await renderApp()
  try {
    const command = Array.from({ length: lineCount }, (_, i) => `value_${i + 1} = ${i + 1}`).join("\n")
    app.emit("approval.request", { call_id: "long", kind, command })
    await app.input(() => app.keys.pressArrow("down"))
    expect(app.frame()).not.toContain("value_15 = 15")
    await app.clickText("value_1 = 1", 2)
    expect(app.frame()).not.toContain("value_15 = 15")
    await app.clickText("value_1 = 1")
    expect(app.frame()).toContain("value_15 = 15")
    await app.clickText("value_15 = 15")
    expect(app.frame()).not.toContain("value_15 = 15")
    await app.clickText(title)
    expect(app.frame()).toContain("value_15 = 15")
    await app.input(() => app.keys.pressKey("e"))
    expect(app.frame()).not.toContain("value_15 = 15")
    expect(app.frame()).toContain("❯ 2.")
    const decisions = () => app.send.mock.calls.filter(([type]) => type === "approval.resolve")
    expect(decisions()).toEqual([])
    await app.input(() => app.keys.pressEnter())
    expect(decisions()).toEqual([["approval.resolve", { call_id: "long", decision: "always", feedback: undefined }]])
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
