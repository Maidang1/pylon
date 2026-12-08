import { test } from "node:test"
import assert from "node:assert/strict"
import { chmodSync, copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { spawn, spawnSync } from "node:child_process"
import { once } from "node:events"

// `bun test` also discovers this file; the npm wrapper's runtime is Node.
// Do not use the test runner's executable (Bun may auto-resolve npm packages).
const node = spawnSync("node", ["-p", "process.execPath"], { encoding: "utf8" }).stdout.trim()
assert.ok(node, "Node is required to test the npm delivery wrapper")
const wrapper = new URL("./cli.cjs", import.meta.url)
const name = "@madinah/pylon-agent"
const platform = `${name}-${process.platform}-${process.arch}`

function fixture(t, payload) {
  const root = mkdtempSync(join(tmpdir(), "pylon-npm-"))
  t.after(() => rmSync(root, { recursive: true, force: true }))
  copyFileSync(wrapper, join(root, "cli.cjs"))
  writeFileSync(join(root, "package.json"), JSON.stringify({
    name, version: "1.2.3", optionalDependencies: { [platform]: "1.2.3" },
  }))
  if (payload) {
    const dir = join(root, "node_modules", platform, "bin")
    mkdirSync(dir, { recursive: true })
    writeFileSync(join(dir, "pylon-agent"), `#!${node}
${payload}
`)
    chmodSync(join(dir, "pylon-agent"), 0o755)
  }
  return root
}

test("npm command runs the platform payload without Bun and preserves arguments and status", t => {
  const root = fixture(t, `console.log(JSON.stringify(process.argv.slice(2))); process.exit(37)`)
  const result = spawnSync(node, [join(root, "cli.cjs"), "--cwd", "workspace with spaces", "--version"], {
    cwd: root, env: { ...process.env, PATH: "" }, encoding: "utf8",
  })
  assert.equal(result.status, 37)
  assert.equal(result.stderr, "")
  assert.deepEqual(JSON.parse(result.stdout), ["--cwd", "workspace with spaces", "--version"])
})

test("missing optional platform package reports an actionable npm error", t => {
  const root = fixture(t)
  const result = spawnSync(node, [join(root, "cli.cjs")], { encoding: "utf8" })
  assert.equal(result.status, 1)
  assert.equal(result.stderr, `Missing ${platform}@1.2.3. Reinstall ${name} with --include=optional.\n`)
})

test("older Node fallback forwards the original signal rather than default SIGTERM", { timeout: 10_000 }, async t => {
  const root = fixture(t, `
    process.on("SIGINT", () => { console.log("received SIGINT"); process.exit(42) })
    process.on("SIGTERM", () => process.exit(43))
    console.log("ready")
    setInterval(() => {}, 1000)
  `)
  const preload = join(root, "old-node.cjs")
  writeFileSync(preload, "process.execve = undefined\n")
  const child = spawn(node, ["--require", preload, join(root, "cli.cjs")], { stdio: ["ignore", "pipe", "pipe"] })
  t.after(() => child.kill("SIGKILL"))
  let output = ""
  let errors = ""
  child.stdout.setEncoding("utf8")
  child.stderr.setEncoding("utf8")
  child.stdout.on("data", chunk => { output += chunk })
  child.stderr.on("data", chunk => { errors += chunk })
  while (!output.includes("ready")) await once(child.stdout, "data")
  const closed = once(child, "close")
  child.kill("SIGINT")
  const [status, signal] = await closed
  assert.equal(status, 42)
  assert.equal(signal, null)
  assert.equal(errors, "")
  assert.match(output, /received SIGINT/)
})

test("pack retains the four native optional packages without runtime install scripts", { timeout: 30_000 }, t => {
  const root = fixture(t)
  const binaries = join(root, "binaries")
  const output = join(root, "output")
  const targets = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]
  mkdirSync(binaries)
  for (const target of targets) writeFileSync(join(binaries, `pylon-agent-${target}`), "native binary fixture")
  const packed = spawnSync(node, [new URL("./pack.mjs", import.meta.url).pathname, "1.2.3", binaries, output], {
    encoding: "utf8", env: { ...process.env, npm_config_cache: join(root, "npm-cache"), npm_config_offline: "true" },
  })
  assert.equal(packed.status, 0, packed.stderr)
  const cli = JSON.parse(readFileSync(join(output, "packages/cli/package.json"), "utf8"))
  assert.deepEqual(cli.bin, { "pylon-agent": "cli.cjs" })
  assert.deepEqual(cli.optionalDependencies, Object.fromEntries(targets.map(target => [`${name}-${target}`, "1.2.3"])))
  assert.equal(cli.scripts, undefined)
  for (const target of targets) {
    const manifest = JSON.parse(readFileSync(join(output, "packages", target, "package.json"), "utf8"))
    const [os, cpu] = target.split("-")
    assert.deepEqual(manifest.os, [os])
    assert.deepEqual(manifest.cpu, [cpu])
    assert.deepEqual(manifest.libc, os === "linux" ? ["glibc"] : undefined)
    assert.equal(manifest.scripts, undefined)
    assert.equal(readFileSync(join(output, "packages", target, "bin/pylon-agent"), "utf8"), "native binary fixture")
  }
})
