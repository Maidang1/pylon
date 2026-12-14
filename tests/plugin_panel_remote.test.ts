import { test } from "bun:test"
import assert from "node:assert/strict"
import { Terminal } from "@xterm/headless"
import { execFileSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { pathToFileURL } from "node:url"
import { cliBinary } from "./helpers/cli"
import { DaemonClient } from "./helpers/daemon-client"

const daemonBin = process.env.PYLON_DAEMON_BIN ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond")

// Serve only a generated, dependency-free package on loopback. Each version
// has its own tarball so npm can keep its regular cache behavior.
function npmFixture(root: string) {
  const name = "fixture-npm-tool"
  const marker = join(root, "postinstall-ran")
  const dir = join(root, "package")
  mkdirSync(join(dir, ".claude-plugin"), { recursive: true })
  const manifest = (version: string) => ({ name, version, scripts: { postinstall: "touch " + marker } })
  const pack = (version: string) => {
    writeFileSync(join(dir, "package.json"), JSON.stringify(manifest(version)))
    writeFileSync(join(dir, ".claude-plugin/plugin.json"), JSON.stringify({ name, version }))
    return execFileSync("tar", ["-czf", "-", "package"], { cwd: root })
  }
  const tarballs = new Map([["1.0.0", pack("1.0.0")], ["2.0.0", pack("2.0.0")]])
  let latest = "1.0.0"
  const server = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(req) {
    const path = new URL(req.url).pathname
    if (path === "/" + name) return Response.json({
      name, "dist-tags": { latest },
      versions: { [latest]: { ...manifest(latest), dist: { tarball: new URL("/" + latest, req.url).href } } },
    }, { headers: { "Cache-Control": "no-store" } })
    const tarball = tarballs.get(path.slice(1))
    return tarball ? new Response(tarball) : new Response("missing", { status: 404 })
  } })
  return { server, marker, upgrade() { latest = "2.0.0" } }
}

test("/plugins registers and refreshes a Git market, binds Git and npm updates to the reviewed source and preserves scope", async () => {
  const root = mkdtempSync("/tmp/pylon-panel-git-")
  const home = join(root, "home"), workspace = join(root, "ws"), socketPath = join(root, "sock")
  mkdirSync(home)
  mkdirSync(workspace)
  const npm = npmFixture(root)
  const env = {
    HOME: root, PATH: process.env.PATH, PYLON_HOME: home, PYLON_DAEMON_BIN: daemonBin, PYLON_SOCK: socketPath,
    PYLON_PYTHON_SCRIPT: resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
    TERM: "xterm-256color", COLORTERM: "truecolor", GIT_ALLOW_PROTOCOL: "file", GIT_CONFIG_NOSYSTEM: "1",
    npm_config_registry: npm.server.url.href, npm_config_fetch_retries: "0", npm_config_update_notifier: "false",
    npm_config_userconfig: join(home, "npmrc"), npm_config_cache: join(home, "npm-cache"),
  }
  const cli = (...args: string[]) => execFileSync(cliBinary, ["plugin", ...args], { cwd: workspace, env, encoding: "utf8" })
  const installed = () => JSON.parse(cli("list", "--json")).plugins as { name: string, version: string, enabled: boolean, scope: string }[]
  const markets = () => JSON.parse(cli("marketplace", "list", "--json")).marketplaces as { name: string, local_dir: string }[]
  writeFileSync(join(home, "config.json"), JSON.stringify({ model: "offline-model", api_key: "fake", base_url: "http://127.0.0.1:1/v1" }))
  const repo = join(root, "fixtures.git")
  const url = pathToFileURL(repo).href
  const manifest = (version: string, path = "nested") => JSON.stringify({
    name: "offline-tools", owner: { name: "Fixture" },
    plugins: [{ name: "git-tool", version, source: { source: "git-subdir", url, path } }],
  })
  const publish = (n: number) => {
    const version = n + ".0.0"
    const files = {
      ".claude-plugin/marketplace.json": manifest(version),
      ".claude-plugin/plugin.json": JSON.stringify({ name: "direct-tool", version }),
      "nested/.claude-plugin/plugin.json": JSON.stringify({ name: "git-tool", version }),
    }
    const data = Object.entries(files).map(([name, body]) =>
      "M 100644 inline " + name + "\ndata " + Buffer.byteLength(body) + "\n" + body + "\n").join("")
    execFileSync("git", ["-C", repo, "fast-import", "--quiet"], {
      env, input: "commit refs/heads/main\ncommitter Fixture <fixture@example.invalid> 1700000000 +0000\ndata 1\nv\n" +
        (n > 1 ? "from refs/heads/main^0\n" : "") + data + "\ndone\n",
    })
  }
  const daemon = Bun.spawn([daemonBin, "--home", home, "--socket", socketPath, "--workspace", workspace], {
    cwd: workspace, env, stdout: "ignore", stderr: "inherit",
  })
  const c = new DaemonClient({ daemonBin, homeDir: home, socketPath, workspace, autoSpawn: false })
  try {
    execFileSync("git", ["init", "-q", "--bare", "--initial-branch=main", repo], { env })
    publish(1)
    await c.connect()
    const attached = c.waitForEvent(e => e.type === "session.snapshot")
    c.createSession("Remote plugin fixture", "remote-plugins")
    await attached
    const screen = new Terminal({ cols: 118, rows: 34, allowProposedApi: true })
    const decoder = new TextDecoder()
    const ui = Bun.spawn([cliBinary, "resume", "remote-plugins"], { cwd: workspace, env, terminal: {
      cols: screen.cols, rows: screen.rows, data(_tty, bytes) { screen.write(decoder.decode(bytes, { stream: true })) },
    } })
    const tty = ui.terminal!
    const frame = () => Array.from({ length: screen.rows }, (_, y) =>
      screen.buffer.active.getLine(screen.buffer.active.viewportY + y)?.translateToString(true)).join("\n")
    const shown = async (text: string, visible = true) => {
      const deadline = Date.now() + 7000
      while (frame().includes(text) !== visible) {
        if (ui.exitCode != null || Date.now() > deadline) throw Error("Waiting for " + text + "\n" + frame())
        await Bun.sleep(15)
      }
    }
    const paste = (value: string) => tty.write("\x1b[200~" + value + "\x1b[201~")
    const source = async (market: boolean) => {
      tty.write("\x01")
      await shown(market ? "Add marketplace" : "Install from source")
      paste(url)
      tty.write("\r")
      await shown(market ? "Register marketplace?" : "Install and enable plugin?")
      await shown("may use the network")
      await shown("fixtures.git")
    }
    try {
      await shown("offline-model")
      paste("/plugins unrelated")
      tty.write("\r")
      await shown("No matching plugins")
      tty.write("\x07")
      await shown("No registered marketplaces")
      await source(true)
      paste("y")
      tty.write("\rn")
      await shown("No registered marketplaces")
      assert.deepEqual(markets(), [])
      await source(true)
      tty.write("y")
      await shown("Added marketplace offline-tools")
      await shown("offline-tools  [git]")
      assert.deepEqual(installed(), [])
      const checkout = markets()[0]!.local_dir
      tty.write("\r")
      await shown("git-tool@offline-tools  [catalog]")
      tty.write("\r")
      await shown("Install and enable plugin?")
      await shown("fixtures.git / nested")
      tty.write("\t")
      await shown("[project]")
      tty.write("y")
      await shown("git-tool  [project · on]")
      tty.write("\r")
      await shown("Disable plugin?")
      tty.write("y")
      await shown("git-tool  [project · off]")
      publish(2)
      tty.write("\x07")
      await shown("offline-tools  [git]")
      tty.write("\x15")
      await shown("Update marketplace?")
      const registry = join(home, "plugins/marketplaces.json")
      const original = readFileSync(registry, "utf8")
      writeFileSync(registry, original.replace("fixtures.git", "other.git"))
      tty.write("y")
      await shown("Plugin source changed")
      await shown("other.git")
      writeFileSync(registry, original)
      tty.write("\x12")
      await shown("fixtures.git")
      tty.write("\x15")
      await shown("Update marketplace?")
      tty.write("y")
      await shown("Updated marketplace offline-tools")
      await shown("offline-tools  [git]")
      tty.write("\x1b")
      await shown("catalog v2.0.0")
      assert.equal(installed()[0]!.version, "1.0.0")
      tty.write("\x15")
      await shown("Update plugin?")
      await shown("fixtures.git / nested")
      const catalog = join(checkout, ".claude-plugin/marketplace.json")
      writeFileSync(catalog, manifest("2.0.0", "changed"))
      tty.write("y")
      await shown("Plugin source changed")
      await shown("fixtures.git / changed")
      assert.equal(installed()[0]!.version, "1.0.0")
      writeFileSync(catalog, manifest("2.0.0"))
      tty.write("\x12")
      await shown("fixtures.git / nested")
      tty.write("\x15")
      await shown("Update plugin?")
      tty.write("y")
      await shown("Updated plugin git-tool (2.0.0)")
      await shown("git-tool  [project · off]")
      assert.equal(installed()[0]!.enabled, false)
      assert.equal(installed()[0]!.scope, "project")
      tty.write("\x07")
      await shown("offline-tools  [git]")
      tty.write("\x1b[3~")
      await shown("Remove marketplace?")
      tty.write("y")
      await shown("Removed marketplace offline-tools")
      await shown("No registered marketplaces")
      assert.equal(existsSync(checkout), false)
      assert.equal(installed()[0]!.version, "2.0.0")
      tty.write("\x1b")
      await shown("Search  offline-tools")
      await source(false)
      tty.write("y")
      await shown("Installed plugin direct-tool (2.0.0)")
      publish(3)
      tty.write("\x1b")
      await shown("Ask Pylon to do anything")
      paste("/plugins direct-tool")
      tty.write("\r")
      await shown("direct-tool  [user · on]")
      tty.write("\x15")
      await shown("Update plugin?")
      await shown("fixtures.git")
      tty.write("y")
      await shown("Updated plugin direct-tool (3.0.0)")
      assert.equal(installed().find(p => p.name === "direct-tool")?.version, "3.0.0")
      tty.write("\x1b")
      await shown("Ask Pylon to do anything")
      paste("/plugins fixture-npm-tool")
      tty.write("\r")
      await shown("No matching plugins")
      tty.write("\x01")
      await shown("Install from source")
      paste("npm:fixture-npm-tool")
      tty.write("\r")
      await shown("Install and enable plugin?")
      await shown("npm (may use the network)")
      tty.write("y")
      await shown("Installed plugin fixture-npm-tool (1.0.0)")
      await shown("fixture-npm-tool  [user · on]")
      npm.upgrade()
      tty.write("\x15")
      await shown("Update plugin?")
      await shown("npm:fixture-npm-tool")
      tty.write("n")
      await shown("Update plugin?", false)
      assert.equal(installed().find(p => p.name === "fixture-npm-tool")?.version, "1.0.0")
      tty.write("\x15")
      await shown("Update plugin?")
      tty.write("y")
      await shown("Updated plugin fixture-npm-tool (2.0.0)")
      assert.equal(installed().find(p => p.name === "fixture-npm-tool")?.version, "2.0.0")
      assert.equal(existsSync(npm.marker), false)
    } finally {
      ui.kill()
      await ui.exited
      tty.close()
      screen.dispose()
    }
  } finally {
    npm.server.stop(true)
    c.close()
    daemon.kill("SIGKILL")
    await daemon.exited
    rmSync(root, { recursive: true, force: true })
  }
}, 40_000)
