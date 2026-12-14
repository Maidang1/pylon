import { expect, test } from "bun:test"
import { editor } from "./helpers/prompt-terminal"

test("kernel shells keep output and stop confirmation tied to the selected job", async () => {
  const ui = await editor()
  const command = "kernel.bash"
  const reply = "kernel.bash_result"
  const jobs = [
    { id: "one", command: "make docs", status: "running", pid: 44, durationMs: 400, persistent: true },
    { id: "two", command: "bun test", status: "running", exitCode: 0, pid: 55, durationMs: 200 },
  ]
  try {
    ui.paste("/shells")
    await ui.seen("› /shells")
    ui.key("\r")
    expect(await ui.request(command)).toEqual({action: "list"})
    ui.send(reply, {action: "list", activities: jobs})
    await ui.seen("Kernel Bash · 2 jobs")
    await ui.seen("persistent")
    await ui.seen("running · pid 55")
    ui.key("\r")
    expect(await ui.request(command, 2)).toEqual({action: "tail", activity_id: "one", lines: 50})
    ui.key("\x1b[B")
    ui.send(reply, {action: "tail", activity_id: "one", tail: "old output"})
    ui.key("m")
    expect(await ui.request(command, 3)).toEqual({action: "tail", activity_id: "two", lines: 200})
    ui.send(reply, {action: "tail", activity_id: "two", tail: "42 tests passed"})
    await ui.seen("42 tests passed")
    expect(ui.frame()).not.toContain("old output")
    ui.key("k")
    await ui.seen("Stop this shell?")
    ui.key("\x1b")
    await ui.seen("Stop this shell?", false)
    expect(ui.count(command)).toBe(3)
    ui.key("k")
    await ui.seen("Stop this shell?")
    ui.key("y")
    expect(await ui.request(command, 4)).toEqual({action: "kill", activity_id: "two"})
    ui.send(reply, {action: "kill", activity_id: "two", killed: true})
    expect(await ui.request(command, 5)).toEqual({action: "list"})
    ui.send(reply, {action: "list", activities: []})
    await ui.seen("No kernel Bash jobs")
    ui.key("\x1b")
    await ui.seen("Kernel Bash · 0 jobs", false)
    ui.paste("/tasks")
    await ui.seen("› /tasks")
    ui.key("\r")
    await ui.seen("b kernel Bash")
    ui.key("b")
    expect(await ui.request(command, 6)).toEqual({action: "list"})
    ui.send("error", {message: "Kernel is not running"})
    await ui.seen("Kernel is not running")
    expect(ui.count("prompt.submit")).toBe(0)
  } finally { await ui.close() }
}, 30_000)
