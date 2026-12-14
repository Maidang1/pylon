import { test, expect } from "bun:test"
import { execFileSync } from "node:child_process"
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs"
import { join, dirname } from "node:path"
import { pathToFileURL } from "node:url"
import { cliBinary } from "./helpers/cli"

function put(root: string, file: string, content: string) {
  const path = join(root, file)
  mkdirSync(dirname(path), { recursive: true })
  writeFileSync(path, content)
}

function fixture() {
  const root = mkdtempSync("/tmp/pylon-package-source-")
  const home = join(root, "home")
  mkdirSync(home)
  const env = { PATH: process.env.PATH, HOME: home, PYLON_HOME: home, GIT_ALLOW_PROTOCOL: "file",
    GIT_CONFIG_NOSYSTEM: "1", npm_config_registry: "http://127.0.0.1:1/", npm_config_fetch_retries: "0",
    npm_config_update_notifier: "false", npm_config_userconfig: join(home, "npmrc") }
  const cli = (...args: string[]) => execFileSync(cliBinary, args, { cwd: root, env, encoding: "utf8", stdio: "pipe" }).trim()
  return { root, home, env, cli, cleanup: () => rmSync(root, { recursive: true, force: true }) }
}

test("Git snapshots follow a moving HEAD, respect pins, survive failures and uninstall offline", () => {
  const { root, home, cli, env, cleanup } = fixture()
  try {
    const repo = join(root, "fixture.git")
    execFileSync("git", ["init", "-q", "--bare", "--initial-branch=main", repo], { env })
    const publish = (version: number) => {
      const files = {
        "package.json": JSON.stringify({ pi: { skills: ["lib/skills"], prompts: ["snippets/**/*.md", "!excluded.md"], themes: ["palette/blue.json"] } }),
        "lib/skills/lint/SKILL.md": "---\nname: lint\ndescription: Lint code\n---\nCheck the patch",
        "snippets/tasks/action.md": "version " + version,
        "snippets/tasks/excluded.md": "do not copy",
        "palette/blue.json": JSON.stringify({ name: "blue", colors: { accent: "#0066ff" } }),
        ".claude-plugin/plugin.json": JSON.stringify({ name: "tiny", version: version + ".0.0", description: "Test plugin" }),
      }
      const data = Object.entries(files).map(([name, body]) =>
        "M 100644 inline " + name + "\ndata " + Buffer.byteLength(body) + "\n" + body + "\n").join("")
      execFileSync("git", ["-C", repo, "fast-import", "--quiet"], {
        env, input: "commit refs/heads/main\ncommitter Fixture <fixture@example.invalid> 1700000000 +0000\ndata 1\nv\n" +
          (version > 1 ? "from refs/heads/main^0\n" : "") + data + "\ndone\n",
      })
    }
    publish(1)
    const hash = execFileSync("git", ["-C", repo, "rev-parse", "HEAD"], { env, encoding: "utf8" }).trim()
    const url = pathToFileURL(repo).href
    const pin = "git:" + url + "@" + hash
    expect(cli("package", "install", url)).toContain("Installed")
    expect(cli("package", "install", pin, "--local")).toContain("Installed")
    expect(() => cli("package", "install", pin)).toThrow("Already installed")
    expect(cli("plugin", "install", pin)).toContain("tiny")
    expect(existsSync(join(home, "prompts/excluded.md"))).toBe(false)
    const entries = JSON.parse(cli("package", "list", "--json")).packages
    expect(entries).toMatchObject([{ kind: "git", scope: "user", pinned: false }, { scope: "project", pinned: true }])
    expect(entries[0].resources).toEqual(["skills/lint", "prompts/action.md", "themes/blue.json"])
    expect(cli("config", "disable", "user/prompts/action.md")).toContain("Disabled")
    expect(JSON.parse(cli("config", "--json")).resources).toContainEqual(expect.objectContaining({
      id: "user/prompts/action.md", source: url, enabled: false,
    }))
    publish(2)
    expect(cli("package", "update", url)).toContain("Skipped pinned")
    const prompt = join(home, "prompts/action.md")
    expect(readFileSync(prompt, "utf8")).toBe("version 2")
    expect(readFileSync(join(root, ".pylon/prompts/action.md"), "utf8")).toBe("version 1")
    renameSync(repo, repo + ".offline")
    expect(() => cli("package", "update", url)).toThrow("git failed")
    expect(readFileSync(prompt, "utf8")).toBe("version 2")
    expect(cli("plugin", "update", "tiny")).toContain("Skipped pinned")
    expect(cli("plugin", "remove", "tiny")).toContain("Removed")
    expect(cli("package", "uninstall", url, "--local")).toContain("Removed")
    expect(cli("package", "remove", pin)).toContain("Removed")
    expect(existsSync(prompt)).toBe(false)
    expect(() => cli("package", "update", url)).toThrow("not installed")
  } finally { cleanup() }
}, 30_000)

test("npm uses only a local registry fixture, ignores scripts and removes by scoped name", async () => {
  const { root, home, cli, env, cleanup } = fixture()
  const name = "@fixture/notes"
  const marker = join(home, "script-ran")
  const manifest = { name, version: "1.0.0", scripts: { postinstall: "touch " + marker } }
  put(root, "package/package.json", JSON.stringify(manifest))
  put(root, "package/prompts/notes.md", "Summarize the patch")
  put(root, "package/.claude-plugin/plugin.json", JSON.stringify({ name: "notebook", version: "1.0.0", description: "Notes" }))
  const tar = execFileSync("tar", ["-czf", "-", "package"], { cwd: root, env })
  let downloads = 0
  const registry = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(req) {
    const path = decodeURIComponent(new URL(req.url).pathname)
    if (path === "/notes.tgz") {
      downloads++
      return new Response(tar)
    }
    if (path !== "/" + name) return new Response("missing", { status: 404 })
    return Response.json({ name, "dist-tags": { latest: "1.0.0" },
      versions: { "1.0.0": { ...manifest, dist: { tarball: new URL("/notes.tgz", req.url).href } } } })
  } })
  try {
    env.npm_config_registry = registry.url.href
    for (const kind of ["package", "plugin"]) {
      const child = Bun.spawn([cliBinary, kind, "install", "npm:" + name + "@1.0.0"], { cwd: root, env, stdout: "pipe", stderr: "pipe" })
      const stderr = await new Response(child.stderr).text()
      expect(await child.exited, stderr).toBe(0)
    }
    expect(downloads).toBeGreaterThan(0)
    expect(readFileSync(join(home, "prompts/notes.md"), "utf8")).toBe("Summarize the patch")
    expect(existsSync(marker)).toBe(false)
    expect(cli("package", "update", "npm:" + name)).toContain("Skipped pinned")
    expect(cli("package", "remove", "npm:" + name)).toContain("Removed")
    expect(cli("plugin", "list")).toContain("notebook")
    expect(cli("plugin", "remove", "notebook")).toContain("Removed")
    expect(existsSync(join(home, "node_modules"))).toBe(false)
  } finally {
    registry.stop(true)
    cleanup()
  }
}, 30_000)
