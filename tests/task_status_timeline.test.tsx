/** @jsxImportSource @opentui/react */
import { type CapturedFrame, RGBA } from "@opentui/core"
import { testRender } from "@opentui/react/test-utils"
import { expect, spyOn, test } from "bun:test"
import { act } from "react"
import { DaemonClient } from "../src/client/daemon-client"
import type { BackgroundTaskInfo, RlmNode } from "../src/client/protocol"
import { BackgroundTasksPanel } from "../src/components/BackgroundTasksPanel"
import { SubagentPanel } from "../src/components/SubagentPanel"
import { TUI_COLORS } from "../src/components/theme"
import { App } from "../src/index"

function expectGlyphColor(frame: CapturedFrame, label: string, glyph: string, color: string) {
  const row = frame.lines.find(line => line.spans.map(span => span.text).join("").includes(label))
  const span = row?.spans.find(span => span.text.includes(glyph))
  expect(span?.fg.toInts()).toEqual(RGBA.fromHex(color).toInts())
}

test("task completion notifications show the daemon outcome and any available summary", async () => {
  let client!: DaemonClient
  const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
    client = this
  })
  const setup = await testRender(<App />, { width: 100, height: 22 })
  try {
    for (const [status, summary, glyph, color] of [
      ["failed", "compiler error", "✗", TUI_COLORS.red],
      ["killed", "", "■", TUI_COLORS.amber],
      ["done", "build ready", "✓", TUI_COLORS.green],
    ] as const) {
      act(() => client["dispatchEvent"]({ type: "bg.task_done", session_id: null, seq: 1,
        payload: { name: "build", status, summary },
      }))
      await setup.renderOnce()
      const label = `Background task [build] ${status}`
      const line = setup.captureCharFrame().split("\n").find(row => row.includes(label))
      expect(line?.trim()).toBe(`${glyph} ${label}${summary ? `: ${summary}` : ""}`)
      expectGlyphColor(setup.captureSpans(), label, glyph, color)
    }
  } finally {
    act(() => setup.renderer.destroy())
    connect.mockRestore()
  }
})

test("attaching a session clears the previous task notification", async () => {
  let client!: DaemonClient
  const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
    client = this
  })
  const setup = await testRender(<App initialSessionId="first" />, { width: 100, height: 22 })
  try {
    act(() => client["dispatchEvent"]({ type: "bg.task_done", session_id: "first", seq: 1,
      payload: { name: "build", status: "failed", summary: "compiler error" },
    }))
    await setup.renderOnce()
    expect(setup.captureCharFrame()).toContain("✗ Background task [build] failed: compiler error")

    act(() => client["dispatchEvent"]({ type: "session.attached", session_id: "second", seq: 2,
      payload: { session_id: "second" },
    }))
    await setup.renderOnce()
    expect(setup.captureCharFrame()).not.toContain("Background task [build]")
  } finally {
    act(() => setup.renderer.destroy())
    connect.mockRestore()
  }
})

const statuses = [
  ["failed", "✗", TUI_COLORS.red],
  ["done", "✓", TUI_COLORS.green],
  ["killed", "■", TUI_COLORS.amber],
  ["running", "●", TUI_COLORS.cyan],
  ["queued", "…", TUI_COLORS.muted],
  ["unknown", "?", TUI_COLORS.dim],
] as const

const tasks: BackgroundTaskInfo[] = statuses.map(([status]) => ({
  id: status, name: `${status}-task`, kind: "shell", status, cmd: "build", elapsed_ms: 1000, summary: "",
}))

test("the background task picker labels selected and unselected options with their status glyph", async () => {
  const setup = await testRender(<BackgroundTasksPanel visible tasks={tasks} toast={null} onKill={() => {}} />, { width: 100, height: 22 })
  try {
    await setup.renderOnce()
    expect(setup.captureCharFrame()).toContain("✓ done-task [done]")
    for (const [status, glyph] of statuses) {
      expect(setup.captureCharFrame()).toContain(`${glyph} ${status}-task [${status}]`)
      act(() => setup.mockInput.pressArrow("down"))
      await setup.renderOnce()
    }
  } finally {
    act(() => setup.renderer.destroy())
  }
})

test("the subagent panel shows each background task's status glyph and color", async () => {
  const setup = await testRender(
    <SubagentPanel nodes={[]} bgTasks={tasks} selectedId={null} onKillBg={() => {}} onSelect={() => {}} onClose={() => {}} />,
    { width: 100, height: 22 },
  )
  try {
    await setup.renderOnce()
    for (const [status, glyph, color] of statuses) {
      const label = `${status}-task (${status}`
      expect(setup.captureCharFrame()).toContain(`${glyph} [shell] ${label}`)
      expectGlyphColor(setup.captureSpans(), label, glyph, color)
    }
  } finally {
    act(() => setup.renderer.destroy())
  }
})

test("a running subagent uses the same glyph in the tree and the background task list", async () => {
  const node: RlmNode = {
    id: "reviewer", session_id: "child", parent_session_id: "root", name: "Reviewer", task: "Review changes",
    status: "running", duration: "1s", tokens: "0", result: "", logs: [],
  }
  const task: BackgroundTaskInfo = {
    id: node.id, kind: "subagent", name: node.name, cmd: node.task, status: node.status, elapsed_ms: 1000, summary: "",
  }
  const setup = await testRender(
    <SubagentPanel nodes={[node]} bgTasks={[task]} selectedId={null} onSelect={() => {}} onKillBg={() => {}} onClose={() => {}} />,
    { width: 100, height: 18 },
  )
  try {
    await setup.renderOnce()
    const frame = setup.captureCharFrame()
    expect(frame).toContain("● Reviewer (running")
    expect(frame).toContain("● [subagent] Reviewer (running")
  } finally {
    act(() => setup.renderer.destroy())
  }
})

test("a folded timeline counts children reported by completed Python steps", async () => {
  let client!: DaemonClient
  const connect = spyOn(DaemonClient.prototype, "connect").mockImplementation(async function (this: DaemonClient) {
    client = this
  })
  const setup = await testRender(<App />, { width: 110, height: 24 })
  let seq = 0
  const emit = (type: string, payload: Record<string, unknown>) => {
    client["dispatchEvent"]({ type, session_id: "root", seq: ++seq, payload })
  }
  try {
    act(() => setup.mockInput.pressKey("o", { ctrl: true }))
    act(() => setup.mockInput.pressKey("o", { ctrl: true }))
    act(() => emit("ptc.exec_start", { id: "batch", code: "await rlm.gather(tasks)" }))
    await setup.renderOnce()
    expect(setup.captureCharFrame()).toContain("Python · RLM activity (ctrl+o to expand)")

    act(() => emit("ptc.exec_end", { id: "batch", ok: true, spawned_subagents: 2 }))
    await setup.renderOnce()
    expect(setup.captureCharFrame()).toContain("Python · Spawned 2 subagents (ctrl+o to expand)")

    act(() => {
      emit("ptc.exec_end", { id: "without-start", ok: true, spawned_subagents: 1 })
      emit("user.message", { text: "Check empty batch" })
      emit("ptc.exec_start", { id: "empty", code: "await rlm.gather([])" })
      emit("ptc.exec_end", { id: "empty", ok: true, spawned_subagents: 0 })
      emit("user.message", { text: "Replay older events" })
      emit("ptc.exec_start", { id: "legacy", code: "await rlm.spawn(task)" })
      emit("ptc.exec_end", { id: "legacy", ok: true })
    })
    await setup.renderOnce()
    expect(setup.captureCharFrame()).toContain("Python · RLM activity (ctrl+o to expand)")

    act(() => emit("ptc.exec_end", { id: "known", ok: true, spawned_subagents: 1 }))
    await setup.renderOnce()
    const summaries = setup.captureCharFrame().split("\n").map(row => row.trim()).filter(row => row.startsWith("Python ·"))
    expect(summaries).toEqual([
      "Python · Spawned 3 subagents (ctrl+o to expand)",
      "Python · Spawned 0 subagents (ctrl+o to expand)",
      "Python · RLM activity (ctrl+o to expand)",
    ])
  } finally {
    act(() => setup.renderer.destroy())
    connect.mockRestore()
  }
})
