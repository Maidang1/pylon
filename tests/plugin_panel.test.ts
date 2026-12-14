import { expect, test } from "bun:test"
import { Terminal } from "@xterm/headless"
import { execFileSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")

test("/plugins confirms native CLI mutations, refreshes keyword matches, and keeps MCP connections separate", async () => {
  const root = mkdtempSync("/tmp/pylon-plugin-panel-")
  const home = join(root, "home"), workspace = join(root, "ws"), socketPath = join(root, "sock")
  mkdirSync(home)
  mkdirSync(workspace)
  const env = { HOME: root, PATH: process.env.PATH, PYLON_HOME: home, PYLON_DAEMON_BIN: daemonBin, PYLON_SOCK: socketPath,
    PYLON_PYTHON_SCRIPT: resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
    TERM: "xterm-256color", COLORTERM: "truecolor" }
  const cli = (...args: string[]) => execFileSync(cliBinary, ["plugin", ...args], { cwd: workspace, env, encoding: "utf8" })
  const installed = () => JSON.parse(cli("list", "--json")).plugins as { name: string; enabled: boolean; scope: string }[]
  const config = join(home, "config.json")
  writeFileSync(config, JSON.stringify({ model: "offline-model", api_key: "fake", base_url: "http://127.0.0.1:1/v1",
    mcpServers: { "peer-tool": { command: join(root, "missing-command"), enabled: false } } }))
  writeFileSync(join(home, "mcp-services.json"), JSON.stringify({ version: 1, entries: [
    { server: "tasks", label: "Tasks", description: "Board issue tracker" },
    { server: "board", label: "Local Board", aliases: ["tracker"], description: "Follow issues", url: "https://ignored.invalid" },
    { server: "peer-tool", label: "Duplicate peer", aliases: ["registered-alias"] },
  ] }))
  function plugin(path: string, name: string, version = "1.2.3") {
    const dir = join(workspace, path, ".claude-plugin")
    mkdirSync(dir, { recursive: true })
    writeFileSync(join(dir, "plugin.json"), JSON.stringify({ name, version, description: "Fixture helper" }))
  }
  plugin("market/format", "fmt-kit")
  plugin("market/broken", "broken")
  plugin("fmt-kit@workspace-tools", "shadow")
  mkdirSync(join(workspace, "market/format/skills/format-doc"), { recursive: true })
  writeFileSync(join(workspace, "market/format/skills/format-doc/SKILL.md"), "---\nname: format-doc\ndescription: Format documentation\n---\nLocal fixture")
  mkdirSync(join(workspace, "market/.claude-plugin"))
  const market = (version: string, source: unknown = "./format") => writeFileSync(join(workspace, "market/.claude-plugin/marketplace.json"), JSON.stringify({
    name: "workspace-tools", owner: { name: "Fixture" }, plugins: [
      { name: "fmt-kit", version, description: "Format docs", keywords: ["prettify"], source },
      { name: "broken", source: "./broken" },
    ],
  }))
  market("1.2.3")
  const daemon = Bun.spawn([daemonBin, "--home", home, "--socket", socketPath, "--workspace", workspace], {
    cwd: workspace, env, stdout: "ignore", stderr: "inherit",
  })
  const c = new DaemonClient({ daemonBin, homeDir: home, socketPath, workspace, autoSpawn: false })
  try {
    expect(cli("marketplace", "add", "./market")).toContain("workspace-tools")
    await c.connect()
    const attached = c.waitForEvent(e => e.type === "session.snapshot")
    c.createSession("Plugin panel", "plugins-test")
    await attached
    const hasSkill = async () => {
      const reply = c.waitForEvent(e => e.type === "skills.state")
      c.send("skills.list")
      return (await reply).payload.skills.some((v: { name: string }) => v.name === "format-doc")
    }
    const screen = new Terminal({ cols: 114, rows: 32, allowProposedApi: true })
    const decoder = new TextDecoder()
    const ui = Bun.spawn([cliBinary, "resume", "plugins-test"], { cwd: workspace, env, terminal: {
      cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) },
    } })
    const tty = ui.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, y) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + y)?.translateToString(true)).join("\n")
    const shown = async (text: string, visible = true) => {
      const deadline = Date.now() + 6500
      while (frame().includes(text) !== visible) {
        if (ui.exitCode != null || Date.now() > deadline) throw Error("Waiting for " + text + "\n" + frame())
        await Bun.sleep(15)
      }
    }
    const paste = (value: string) => tty.write("\x1b[200~" + value + "\x1b[201~")
    const search = async (keyword: string) => {
      await shown("Plugins and MCP", false)
      await shown("Ask Pylon to do anything")
      paste("/plugins " + keyword)
      tty.write("\r")
      await shown("Search  " + keyword)
    }
    try {
      await shown("offline-model")
      await search("tracker issue")
      await shown("Local Board  [MCP · setup]")
      await shown("Tasks  [MCP · setup]")
      expect(frame().indexOf("Local Board")).toBeLessThan(frame().indexOf("Tasks  [MCP"))
      tty.write("\x1b[6~")
      await shown("Board issue tracker")
      tty.write("\x1b[5~")
      await shown("Follow issues")
      tty.write("\x1b[A")
      tty.write("\r")
      await shown("mcp add board --url <URL>")
      expect(frame()).not.toContain("ignored.invalid")
      expect(installed()).toEqual([])
      tty.write("\t")
      await shown("No matching plugins")
      tty.write("\t\t")
      await shown("Local Board  [MCP · setup]")
      tty.write("\x1b")
      await search("registered-alias")
      await shown("peer-tool  [MCP · user]  disabled")
      expect(frame()).not.toContain("Duplicate peer")
      tty.write("\x0f")
      await shown("Plugins and MCP", false)
      await shown("peer-tool")
      tty.write("\x1b")
      await search("prettify workspace-tools")
      await shown("fmt-kit@workspace-tools  [catalog]")
      await shown("local marketplace directory")
      tty.write("\r")
      await shown("Install and enable plugin?")
      await shown("fmt-kit@workspace-tools  [user]")
      await shown("/market/format")
      paste("y")
      tty.write("\r\x1b")
      await shown("Install and enable plugin?", false)
      expect(installed()).toEqual([])
      tty.write("\r")
      await shown("Install and enable plugin?")
      tty.write("\t")
      await shown("fmt-kit@workspace-tools  [project]")
      tty.write("y")
      await shown("fmt-kit  [project · on]")
      await shown("Installed plugin fmt-kit")
      expect(frame()).not.toContain("[catalog]")
      expect(installed()).toMatchObject([{ name: "fmt-kit", scope: "project", enabled: true }])
      expect(await hasSkill()).toBe(true)
      tty.write("\r")
      await shown("Disable plugin?")
      tty.write("y")
      await shown("fmt-kit  [project · off]")
      expect(await hasSkill()).toBe(false)
      // Only the installed copy knows "helper", only the catalog knows "prettify".
      tty.write("\x1b")
      await search("helper prettify")
      await shown("fmt-kit  [project · off]")
      await shown("/market/format")
      plugin("market/format", "fmt-kit", "2.0.0")
      market("2.0.0")
      tty.write("\x12")
      await shown("catalog v2.0.0")
      tty.write("\x15")
      await shown("Update plugin?")
      await shown("fmt-kit@workspace-tools  [project]")
      await shown("/market/format")
      tty.write("n")
      await shown("Update plugin?", false)
      expect(installed()).toMatchObject([{ version: "1.2.3", enabled: false }])
      tty.write("\x15")
      await shown("Update plugin?")
      // Replace the selected source after confirmation opens. No fetch is allowed.
      market("2.0.0", "./broken")
      tty.write("y")
      await shown("Plugin source changed")
      await shown("/market/broken")
      expect(installed()).toMatchObject([{ version: "1.2.3", enabled: false }])
      market("2.0.0")
      tty.write("\x12")
      await shown("/market/format")
      tty.write("\x15")
      await shown("Update plugin?")
      tty.write("y")
      await shown("Updated plugin fmt-kit (2.0.0)")
      await shown("fmt-kit  [project · off]")
      expect(installed()).toMatchObject([{ version: "2.0.0", scope: "project", enabled: false }])
      expect(await hasSkill()).toBe(false)
      tty.write("\r")
      await shown("Enable plugin?")
      tty.write("n")
      await shown("Enable plugin?", false)
      expect(installed()[0]?.enabled).toBe(false)
      tty.write("\r")
      await shown("Enable plugin?")
      tty.write("y")
      await shown("fmt-kit  [project · on]")
      expect(await hasSkill()).toBe(true)
      tty.write("\x1b")
      await search("prettify")
      await shown("fmt-kit  [project · on]")
      tty.write("\x1b[3~")
      await shown("Remove plugin?")
      tty.write("\x1b")
      await shown("Remove plugin?", false)
      expect(installed()).toHaveLength(1)
      tty.write("\x1b[3~")
      await shown("Remove plugin?")
      tty.write("y")
      await shown("Removed plugin fmt-kit")
      await shown("fmt-kit@workspace-tools  [catalog]")
      expect(installed()).toEqual([])
      expect(await hasSkill()).toBe(false)
      expect(existsSync(join(workspace, ".pylon/plugins/installed/fmt-kit"))).toBe(false)

      // The package changed after marketplace registration. The CLI must
      // refuse a different target and show the underlying error in the panel.
      plugin("market/broken", "different")
      tty.write("\x1b")
      await search("broken")
      await shown("broken@workspace-tools  [catalog]")
      tty.write("\r")
      await shown("Install and enable plugin?")
      tty.write("y")
      await shown("different manifest name")
      expect(installed()).toEqual([])
      await shown("broken@workspace-tools  [catalog]")
      expect(frame()).toContain("different manifest name")
      plugin("market/broken", "broken")
      tty.write("\r")
      await shown("Install and enable plugin?")
      tty.write("y")
      await shown("broken  [user · on]")
      expect(installed()).toMatchObject([{ name: "broken", scope: "user" }])

      // Real daemon error after another client changed the installed set.
      cli("remove", "broken")
      tty.write("\r")
      await shown("Disable plugin?")
      tty.write("y")
      await shown("Plugin 'broken' is not installed.")
      await shown("broken@workspace-tools  [catalog]")
      tty.write("\x1b")
      await search("peer-tool")
      await shown("External MCP connection")
      tty.write("\x15")
      await shown("Only an installed plugin can be updated")
      tty.write("\x1b[3~")
      await shown("Only an installed plugin can be removed")
      expect(JSON.parse(readFileSync(config, "utf8")).mcpServers["peer-tool"].enabled).toBe(false)
      tty.write("\r")
      await shown("Enable MCP connection?")
      tty.write("y")
      await shown("peer-tool  [MCP · user]  failed")
      expect(JSON.parse(readFileSync(config, "utf8")).mcpServers["peer-tool"].enabled).toBe(true)
      expect(frame()).not.toContain("Installed plugin")
      expect(installed()).toEqual([])
      tty.write("\r")
      await shown("Disable MCP connection?")
      tty.write("y")
      await shown("peer-tool  [MCP · user]  disabled")
      expect(JSON.parse(readFileSync(config, "utf8")).mcpServers["peer-tool"].enabled).toBe(false)
      writeFileSync(join(workspace, "market/.claude-plugin/marketplace.json"), "{")
      tty.write("\x12")
      await shown("Marketplace 'workspace-tools' failed to load")
      expect(frame()).toContain("peer-tool  [MCP · user]  disabled")
    } finally {
      ui.kill()
      await ui.exited
      tty.close()
      screen.dispose()
    }
  } finally {
    c.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    rmSync(root, { recursive: true, force: true })
  }
}, 35_000)

test("a reviewed local source cannot turn into a checkout or change a different scope", () => {
  const root = realpathSync(mkdtempSync("/tmp/pylon-plugin-source-"))
  const home = join(root, "home"), ws = join(root, "workspace")
  const dir = join(ws, "local market", "plugin dir")
  const source = "--expect-local=" + dir
  const env = { HOME: root, PYLON_HOME: home, PATH: "" }
  const cli = (...args: string[]) => Bun.spawnSync([cliBinary, "plugin", ...args], { cwd: ws, env })
  const list = () => JSON.parse(cli("list", "--json").stdout.toString()).plugins as { version: string, scope: string }[]
  const version = (version: string) => writeFileSync(join(dir, ".claude-plugin/plugin.json"), JSON.stringify({ name: "sample", version }))
  const market = (source: unknown) => writeFileSync(join(ws, "local market/.claude-plugin/marketplace.json"),
    JSON.stringify({ name: "fixtures", owner: { name: "Fixture" }, plugins: [{ name: "sample", source }] }))
  try {
    mkdirSync(home)
    mkdirSync(join(dir, ".claude-plugin"), { recursive: true })
    mkdirSync(join(ws, "local market/.claude-plugin"))
    version("1.0.0")
    market("./plugin dir")
    expect(cli("marketplace", "add", "./local market").exitCode).toBe(0)
    expect(cli("install", "sample@fixtures", source).exitCode).toBe(0)
    expect(cli("install", dir, source, "--local").exitCode).toBe(0)
    version("2.0.0")
    expect(cli("update", source).exitCode).toBe(1)
    expect(cli("update", "sample", source, "--local").exitCode).toBe(0)
    const snapshot = list()
    expect(snapshot.find(p => p.scope === "user")?.version).toBe("1.0.0")
    expect(snapshot.find(p => p.scope === "project")?.version).toBe("2.0.0")
    // Even a local file:// Git URL must be rejected before starting Git.
    market({ source: "git", url: "file://" + join(root, "nonexistent.git") })
    expect(cli("search", "--json").stdout.toString()).not.toContain("nonexistent.git")
    for (const args of [["install", "sample@fixtures"], ["update", "sample"]]) {
      const rejected = cli(...args, source)
      expect(rejected.exitCode).toBe(1)
      expect(rejected.stderr.toString()).toContain("Plugin source changed")
    }
    expect(list()).toEqual(snapshot)
  } finally {
    rmSync(root, { recursive: true, force: true })
  }
})
