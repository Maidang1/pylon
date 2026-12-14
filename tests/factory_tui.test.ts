import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("Factory run inspector follows a live guard through an output, a failure and the event log", async () => {
  await withSessionDaemon(async f => {
    const dir = join(f.ws, ".pylon/machines/check")
    mkdirSync(dir, { recursive: true })
    writeFileSync(join(dir, "machine.toml"), `format = 1
name = "check"
description = "Inspect the live decision"
version = 1
[run]
budget = "60s"
max_parallel = 2
failure_policy = "escalate"
[states.pick]
entry = true
kind = "python"
run = "steps.py:pick"
outputs = { valid = "bool" }
route = { on = "valid", true = "accept", false = "reject" }
[states.accept]
kind = "python"
run = "steps.py:accept"
[states.reject]
kind = "python"
run = "steps.py:reject"
`)
    const source = `from pathlib import Path
import time

def pick(inputs):
    return {"valid": True}

def accept(inputs):
    while not Path("finish").exists():
        time.sleep(0.05)
    if not Path("repaired").exists():
        raise ValueError("expected inspector failure")
    return {}

def reject(inputs):
    return {}
${"# spacer\n".repeat(20)}# end of original script
`
    writeFileSync(join(dir, "steps.py"), source)
    await f.snapshot("session.create", { session_id: "inspect-run" })
    await f.request("mode.set", { mode: "full_access" }, "mode.changed")
    await f.prompt("inspect run details")
    await f.request("factory.control", { action: "enable" }, "factory.activity")
    const started = await f.request("factory.control", { action: "start", path: dir }, "factory.activity")
    const runId = started.payload.runs[0].run_id
    const screen = new Terminal({ cols: 104, rows: 28, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, "resume", "inspect-run"], {
      cwd: f.ws,
      env: { ...process.env, PYLON_DAEMON_BIN: f.bin, PYLON_HOME: f.home, PYLON_SOCK: join(f.home, "../daemon.sock"),
        TERM: "xterm-256color", COLORTERM: "truecolor" },
      terminal: { cols: 104, rows: 28, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = proc.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, i) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true)).join("\n")
    async function shown(text: string) {
      const deadline = Date.now() + 10_000
      while (!frame().includes(text)) {
        if (proc.exitCode != null || Date.now() > deadline) throw Error(`Missing ${text}\n${frame()}`)
        await Bun.sleep(20)
      }
    }
    try {
      await shown("answer: inspect run details")
      const command = "/factory graph " + runId
      tty.write("\x1b[200~" + command + "\x1b[201~")
      await shown("› " + command)
      tty.write("\r")
      await shown("Factory · graph")
      await shown("╔")
      await shown("▸✓ pick")
      await shown("Active · accept")
      await shown("valid == true  ✓ fired #")
      expect(frame()).toContain("Budget")
      expect(frame()).toContain("1/2 parallel")
      expect(frame()).toContain("valid == false")
      expect(frame()).not.toContain("valid == false  ✓")
      screen.resize(58, 28)
      tty.resize(58, 28)
      await shown("↑↓ nodes")
      expect(frame()).toContain("Start → pick")
      expect(frame()).not.toContain("╔")
      screen.resize(104, 28)
      tty.resize(104, 28)
      await shown("▸✓ pick")
      tty.write("\r")
      await shown("valid = true")
      tty.write("\r")
      await shown("Factory · files · pick · done")
      await shown("Template  steps.py")
      await shown("Artifact  outputs/valid.json")
      tty.write("\r")
      await shown("Factory · steps.py")
      await shown("def pick(inputs):")
      expect(frame()).not.toContain("end of original script")
      tty.write("\x1b[F")
      await shown("end of original script")
      tty.write("\x1b")
      await shown("Factory · files")
      tty.write("\x1b[B")
      await shown("Path: outputs/valid.json")
      tty.write("\r")
      await shown("Factory · outputs/valid.json")
      expect(frame()).toMatch(/^\s*true\s*$/m)
      tty.write("\x1b")
      await shown("Factory · files")
      tty.write("\x1b")
      await shown("valid = true")
      tty.write("\x1b")
      await shown("Enter inspect")
      tty.write("\x1b[B")
      await shown("Depends on · pick")
      await shown("▸● accept")
      writeFileSync(join(f.ws, "finish"), "")
      await shown("pick → accept  failed")
      tty.write("\r")
      await shown("expected inspector failure")
      tty.write("f")
      await shown("Factory · files · accept · failed")
      await shown("Artifact  error.txt")
      tty.write("\x1b[F")
      await shown("Path: error.txt")
      await shown("expected inspector failure")
      tty.write("e")
      await shown("Factory · events")
      await shown("milestone  paused")
      await shown("node_error")
      tty.write("l")
      await shown("Factory runs · workspace")
      await shown("g graph")
      writeFileSync(join(f.ws, "repaired"), "")
      tty.write("u")
      await shown("attempt 2")
      await shown("pick → accept  done")
      tty.write("g")
      await shown("Factory · graph")
      await shown("Active · none")
      tty.write("e")
      await shown("milestone  finished")
      writeFileSync(join(dir, "steps.py"), "raise RuntimeError('changed after completion')\n")
      const graph = await f.request("factory.control", { action: "graph", run_id: runId }, "factory.activity")
      expect(JSON.stringify(graph.payload)).not.toContain("end of original script")
      const files = await f.request("factory.control", { action: "files", run_id: runId }, "factory.activity")
      expect(files.payload.runs[0]).toEqual({
        run_id: runId, files: [{ path: "steps.py", text: source, truncated: false }],
        state_files: ["pick", "accept", "reject"].map(state => ({ state, paths: ["steps.py"] })),
      })
      const denied = await f.request("factory.control", { action: "files", run_id: runId, path: join(dir, "steps.py") }, "error")
      expect(denied.payload.message).toContain("InvalidFactoryFilesRequest")
      expect(f.modelInputs).toHaveLength(1)
    } finally {
      writeFileSync(join(f.ws, "finish"), "")
      proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
  })
}, 45_000)
