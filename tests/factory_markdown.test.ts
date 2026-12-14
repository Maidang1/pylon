import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("Factory renders saved Markdown, inline diagrams and answers, then switches back to source", async () => {
  await withSessionDaemon(async f => {
    const machine = join(f.ws, ".pylon/machines/map")
    mkdirSync(machine, { recursive: true })
    writeFileSync(join(machine, "machine.toml"), `format = 1
name = "map"
description = "Inspect a diagram"
version = 1
[states.review]
entry = true
agent = { prompt = "prompt.md" }
`)
    const source = [
      "Read this plan.", "", "## Decision map", "", "Check **both** paths.", "",
      "- [x] Inspect input", "",
      "```mermaid", "flowchart TB", 'plan["计划"] -->|pass| accept([Ready])', "plan -->|retry| revise{Fix?}", "```",
      "", "After the diagram.", "", "~~~mermaid", "sequenceDiagram", "A->>B: hidden source", "~~~",
      "", Array.from({ length: 240 }, (_, i) => `fileword-${i}`).join(" "), "", "Last **line**.",
    ].join("\n")
    writeFileSync(join(machine, "prompt.md"), source)
    await f.snapshot("session.create", { session_id: "factory-md" })
    await f.prompt("inspect markdown")
    await f.request("factory.control", { action: "enable" }, "factory.activity")
    const start = await f.request("factory.control", { action: "start", path: machine }, "factory.activity")
    const run = start.payload.runs[0].run_id
    const screen = new Terminal({ cols: 102, rows: 36, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, "resume", "factory-md"], {
      cwd: f.ws, env: { ...process.env, PYLON_DAEMON_BIN: f.bin, PYLON_HOME: f.home,
        PYLON_SOCK: join(f.home, "../daemon.sock"), TERM: "xterm-256color", COLORTERM: "truecolor" },
      terminal: { cols: 102, rows: 36, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = proc.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, i) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true, 0, screen.cols)).join("\n")
    async function shown(text: string) {
      const deadline = Date.now() + 9000
      while (!frame().includes(text)) {
        if (proc.exitCode != null || Date.now() > deadline) throw Error(`Missing ${text}\n${frame()}`)
        await Bun.sleep(20)
      }
    }
    try {
      await shown("answer: inspect markdown")
      tty.write(`\x1b[200~/factory graph ${run}\x1b[201~`)
      await shown("› /factory graph " + run)
      tty.write("\r")
      await shown("Start → review  done")
      tty.write("\r")
      await shown("answer: Read this plan.")
      await shown("▌ Decision map")
      expect(frame()).toContain("Check both paths.")
      tty.write("\r")
      await shown("Template  prompt.md")
      await shown("☑ Inspect input")
      tty.write("\r")
      await shown("Factory · prompt.md")
      await shown("[mermaid sequenceDiagram not rendered]")
      for (const part of ["┌", "│ plan", "计划", "▼ pass", "▼ retry", "Ready", "Fix?", "After the diagram.", "v source"])
        expect(frame()).toContain(part)
      for (const part of ["flowchart TB", "hidden source", "**both**", "```mermaid"])
        expect(frame()).not.toContain(part)
      tty.write("v")
      await shown("flowchart TB")
      expect(frame()).toContain("## Decision map")
      expect(frame()).toContain("v render")
      tty.write("v")
      await shown("▌ Decision map")
      screen.resize(45, 28)
      tty.resize(45, 28)
      await shown("plan → accept · pass")
      expect(frame()).toContain("plan → revise · retry")
      expect(frame()).not.toContain("┌")
      tty.write("\x1b[F")
      await shown("fileword-239")
      await shown("Last line.")
      tty.write("v")
      await shown("flowchart TB")
      tty.write("v")
      await shown("fileword-239")
      tty.write("\x1b")
      await shown("Factory · files")
      tty.write("\x1b[B")
      await shown("Path: result.md")
      await shown("answer: Read this plan.")
      expect(frame()).toContain("Check both paths.")
      expect(f.modelInputs).toHaveLength(2)
    } finally {
      proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
  })
}, 45_000)
