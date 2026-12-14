import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { execFileSync } from "node:child_process"
import { mkdirSync, writeFileSync } from "node:fs"
import { join } from "node:path"
import { cliBinary } from "./helpers/cli"
import { withSessionDaemon } from "./fixtures/session-daemon"

test("CLI config, daemon discovery and interactive plugin search share local resources", async () => {
  await withSessionDaemon(async ({ home, ws, bin, snapshot, request, prompt }) => {
    const env = { ...process.env, HOME: home, PYLON_DAEMON_BIN: bin, PYLON_HOME: home,
      PYLON_SOCK: join(home, "../daemon.sock"), TERM: "xterm-256color", COLORTERM: "truecolor" }
    const cli = (...args: string[]) => execFileSync(cliBinary, args, { cwd: ws, env, encoding: "utf8" })
    mkdirSync(join(ws, "kit/skills"), { recursive: true })
    writeFileSync(join(ws, "kit/skills/inspector.md"), "---\nname: inspector\ndescription: Inspect changes\n---\nCheck the patch")
    mkdirSync(join(ws, "kit/themes"))
    writeFileSync(join(ws, "kit/themes/river.json"), JSON.stringify({ name: "River", colors: { accent: "#0055aa" } }))
    expect(cli("package", "install", "kit", "--local")).toContain("Installed")
    mkdirSync(join(ws, "market/.claude-plugin"), { recursive: true })
    mkdirSync(join(ws, "market/editor/.claude-plugin"), { recursive: true })
    const plugin = { name: "editor", description: "Editor helper", version: "1.0.0" }
    writeFileSync(join(ws, "market/editor/.claude-plugin/plugin.json"), JSON.stringify(plugin))
    writeFileSync(join(ws, "market/.claude-plugin/marketplace.json"), JSON.stringify({
      name: "local-tools", owner: { name: "Fixture" }, plugins: [{ ...plugin, keywords: ["compose"], source: "./editor" }],
    }))
    expect(cli("plugin", "marketplace", "add", "market")).toContain("local-tools")
    await snapshot("session.create", { session_id: "tools" })
    // Finish the attach-time skills snapshot before requesting a fresh catalog.
    await request("rpc.flush", { request_id: "attached" }, "rpc.flushed")
    const skills = async () => (await request("skills.list", {}, "skills.state")).payload.skills as { name: string }[]
    expect((await skills()).some(s => s.name === "inspector")).toBe(true)
    expect(cli("config", "disable", "project/skills/inspector")).toContain("Disabled")
    expect((await skills()).some(s => s.name === "inspector")).toBe(false)
    expect(cli("config", "toggle", "project/skills/inspector")).toContain("Enabled")
    expect((await skills()).some(s => s.name === "inspector")).toBe(true)
    const results = (await request("plugins.list", { search: "COMPOSE" }, "plugins.state")).payload
    expect(results.catalog).toMatchObject([{ name: "editor", marketplace: "local-tools" }])
    expect(cli("plugin", "install", "editor@local-tools")).toContain("editor")
    await prompt("tools ready")
    const screen = new Terminal({ cols: 132, rows: 38, allowProposedApi: true })
    const decoder = new TextDecoder()
    const proc = Bun.spawn([cliBinary, "resume", "tools"], {
      cwd: ws, env, terminal: { cols: screen.cols, rows: screen.rows,
        data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) } },
    })
    const tty = proc.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, i) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + i)?.translateToString(true).trim()).filter(Boolean).join("\n")
    async function shown(needle: string, visible = true) {
      const start = Date.now()
      while (frame().includes(needle) !== visible) {
        if (proc.exitCode != null || Date.now() - start > 6500) throw Error("Expected " + needle + "\n" + frame())
        await Bun.sleep(15)
      }
    }
    async function command(value: string) {
      tty.write("\x1b[200~" + value + "\x1b[201~")
      await shown("› " + value)
      tty.write("\r")
    }
    try {
      await shown("tools ready")
      await command("/config resources")
      await shown("[x] builtin/skills/")
      tty.write("\x1b[A")
      await shown("[x] project/themes/river.json")
      tty.write("\x1b[B")
      await shown("› [x] builtin/skills/")
      tty.write("\r")
      await shown("[ ] builtin/skills/")
      expect(JSON.parse(cli("config", "--json")).resources.some((r: { enabled: boolean }) => !r.enabled)).toBe(true)
      tty.write("\x1b")
      await shown("Resources · skills", false)
      await command("/theme River")
      await shown("Theme: River")
      await command("/plugins edi")
      await shown("editor  [user · on]")
      tty.write("z")
      await shown("No matching plugins")
      tty.write("\x7f")
      await shown("editor  [user · on]")
      tty.write("\r")
      await shown("Disable plugin?")
      expect(JSON.parse(cli("plugin", "list", "--json")).plugins[0].enabled).toBe(true)
      tty.write("y")
      await shown("editor  [user · off]")
      expect(JSON.parse(cli("plugin", "list", "--json")).plugins[0].enabled).toBe(false)
    } finally {
      proc.kill()
      await proc.exited
      tty.close()
      screen.dispose()
    }
  })
}, 40_000)
