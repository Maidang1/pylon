import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("native TUI manages another session's heartbeat, names a new chat and runs a library machine", async () => {
  await withSessionDaemon(async ({ home, ws, bin, snapshot, prompt, request, modelInputs, replay, restart }) => {
    const machine = join(ws, ".pylon/machines/report")
    mkdirSync(machine, { recursive: true })
    writeFileSync(join(machine, "machine.toml"), `format = 1
name = "report"
description = "Shared machine"
version = 1
[states.review]
entry = true
agent = { prompt = "prompt.md" }
`)
    writeFileSync(join(machine, "prompt.md"), "inspect parser")
    await snapshot("session.create", { session_id: "reminders" })
    await request("schedule.add", { prompt: "Build check", every_seconds: 600, delivery_mode: "follow_up" }, "long_tasks.state")
    await snapshot("session.create", { session_id: "work" })
    await prompt("ready for commands")
    const screen = new Terminal({ cols: 136, rows: 42, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, "resume", "work"], {
      cwd: ws,
      // The fixture owns this daemon. A freshly unpacked client must not
      // replace it with a different executable on the first attach.
      env: { ...process.env, PYLON_DAEMON_BIN: bin, PYLON_HOME: home, PYLON_SOCK: join(home, "../daemon.sock"),
        PYLON_MACHINES_DIR: join(home, "empty-bundle"), TERM: "xterm-256color", COLORTERM: "truecolor" },
      terminal: { cols: 136, rows: 42, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    let factoryId: string | undefined
    const tty = proc.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, i) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
    async function shown(text: string, visible = true) {
      const start = Date.now()
      while (frame().includes(text) !== visible) {
        if (proc.exitCode != null || Date.now() - start > 7000) throw Error(`Expected ${text} visibility ${visible}\n${frame()}`)
        await Bun.sleep(15)
      }
    }
    async function submit(command: string) {
      tty.write("\x1b[200~" + command + "\x1b[201~")
      await shown("› " + command)
      tty.write("\r")
    }
    try {
      await shown("ready for commands")
      await submit("/login")
      await shown("API Config")
      tty.write("\x1b")
      await shown("API Config", false)
      await submit("/traces")
      await shown("Local trace status")
      tty.write("p")
      await shown("Local trace preview")
      await shown("Active branch")
      await shown("assistant")
      tty.write("\x1b")
      await shown("Local trace preview", false)
      await submit("/heartbeats")
      await shown("Build check")
      await shown("follow-up")
      tty.write("p")
      await shown("paused")
      tty.write("p")
      await shown("scheduled")
      tty.write("s")
      await shown("Stop this heartbeat?")
      tty.write("y")
      await shown("No heartbeats.")
      tty.write("\x1b")
      await shown("No heartbeats.", false)
      await shown("ready for commands")
      await submit("/rlm-max-depth 3 --global")
      await shown("saved as global default")
      await submit('/new --name "Named work" -- first instruction')
      await shown("answer: first instruction")
      await submit("/session")
      await shown("Session: ")
      await shown("Named work")
      await submit("/rlm-max-depth")
      await shown("Maximum subagent depth: 3")
      await submit("/speed on")
      await shown("tok/s · avg ")
      await submit("/factory")
      await shown("Shared machine")
      tty.write("x")
      await shown("Use /factory on")
      await submit("/factory on")
      await shown("Open /factory to choose")
      await submit("/factory")
      await shown("Shared machine")
      tty.write("\r")
      await shown("Valid machine")
      await shown("Start → review")
      await submit("/factory run report")
      await shown("Factory · report · done")
      await shown("answer: inspect parser")
      await submit("/context")
      await shown("Session tree · 3 tokens")
      expect(frame()).toContain("› /factory run report")
      expect(frame()).not.toContain("b64decode")
      expect(modelInputs.map(input => input.at(-1)?.content)).toEqual(["ready for commands", "first instruction", "inspect parser"])
      await shown("Working (", false)
      const list = await request("session.list", { query: "Factory · report" }, "session.list_result")
      factoryId = list.payload.sessions[0]?.id
      expect(factoryId).toBeTruthy()
      await submit("/factory")
      await shown("Shared machine")
      tty.write("b")
      await shown("Factory runs · workspace")
      await shown("Start → review  done")
      await shown("answer: inspect parser")
      tty.write("m")
      await shown("Shared machine")
      tty.write("l")
      await shown("Start → review  done")
      tty.write("\x1b")
      await shown("Factory runs · workspace", false)
      expect((await request("heartbeat.list", {}, "heartbeat.list_result")).payload.heartbeats).toEqual([])
    } finally {
      proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
    await restart()
    await snapshot("session.attach", { session_id: factoryId })
    expect(replay.filter(e => e.type === "factory.report").map(e => e.payload.status)).toEqual(["done"])
    await request("session.info", {}, "session.info_result")
    const nodes = replay.findLast(e => e.type === "rlm.tree_update")?.payload.nodes
    expect(nodes).toContainEqual(expect.objectContaining({ name: "review", input_tokens: 1, output_tokens: 2 }))
  })
}, 40_000)

test("a Factory budget stop fails the driver turn, retains its report and leaves the next turn usable", async () => {
  await withSessionDaemon(async ({ ws, snapshot, request, replay, waitForIdle }) => {
    const dir = join(ws, "limited")
    mkdirSync(dir)
    writeFileSync(join(dir, "machine.toml"), `format = 1
name = "limited"
description = "Stop when the child budget is exhausted"
version = 1
[run]
max_children = 1
[states.pick]
entry = true
agent = { prompt = "task.md" }
next = "review"
[states.review]
agent = { prompt = "task.md" }
`)
    writeFileSync(join(dir, "task.md"), "inspect queue")
    await snapshot("session.create", { session_id: "capped", factory_cli: true })
    const text = `!await rlm.factory._run_cli({"path":${JSON.stringify(dir)}})`
    // turn.finished reports the outcome before the daemon releases the busy slot.
    const [, end] = await Promise.all([waitForIdle(), request("prompt.submit", { text }, "turn.finished")])
    expect(end.payload.outcome).toBe("failed")
    expect(replay.find(e => e.type === "ptc.exec_end")?.payload.ok).toBe(true)
    const report = replay.find(e => e.type === "factory.report")?.payload
    expect(report).toMatchObject({ status: "budget_exceeded", reason: "run.max_children", children: 1 })
    const next = await request("prompt.submit", { text: '!print("check the notes")' }, "turn.finished")
    expect(next.payload.outcome).toBe("completed")
  })
}, 30_000)
