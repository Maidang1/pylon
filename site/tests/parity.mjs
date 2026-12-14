import assert from "node:assert/strict"
import { readFileSync } from "node:fs"
import { join } from "node:path"
import test from "node:test"
import { cli, flags, primeCurrent, slash } from "../src/pages/parity-commands.ts"
import { workers } from "../src/pages/parity-worker.ts"

const root = new URL("../../", import.meta.url)
const local = file => readFileSync(new URL(file, root), "utf8")

test("the command and worker indexes point to local implementations", () => {
  assert.deepEqual([slash.length, cli.length, flags.length], [41, 42, 43])
  for (const [command, , , file] of [...slash, ...cli, ...flags]) {
    assert.ok(local(file).length, command)
  }
  assert.equal(workers.length, 104)
  assert.equal(new Set(workers.map(([name]) => name)).size, workers.length)
  const commands = local("zig/core/protocol/commands.zig")
  for (const [name, , behavior, module, line] of workers) {
    const source = local("zig/clients/rpc/" + module + ".zig")
    // Custom messages share the native session.custom action enum.
    const handler = module === "custom" ? commands : source
    assert.match(handler, new RegExp("\\b" + name + "\\b"), name)
    assert.ok(behavior.trim() && Number.isInteger(line), name)
  }
})

// With a checkout of the pinned revision this also verifies every upstream
// link and detects added, removed and renamed dispatch arms without network I/O.
const checkout = process.env.PRIME_AGENT_SOURCE
if (checkout) test("worker names and anchors match the pinned Prime dispatcher", () => {
  assert.ok(primeCurrent.includes("35ca7fa9306b22c0d4c850a8c55c55edbd1fd618"))
  const file = readFileSync(join(checkout, "crates/pa-daemon/src/worker/commands.rs"), "utf8")
  const lines = file.split("\n")
  const start = lines.findIndex(line => line.includes("match command_type {"))
  const end = lines.findIndex((line, i) => i > start && line.includes("other => response_failure"))
  assert.ok(start >= 0 && end > start)
  const actual = []
  for (let i = start + 1; i < end; i++) {
    if (!/^\s*".*=>/.test(lines[i])) continue
    for (const match of lines[i].split("=>")[0].matchAll(/"([a-z0-9_]+)"/g)) {
      actual.push([match[1], i + 1])
    }
  }
  assert.deepEqual(workers.map(([name, , , , line]) => [name, line]), actual)
})

if (checkout) test("the 126 command and option links resolve to their registry entries", () => {
  const read = file => readFileSync(join(checkout, "crates", file), "utf8").split("\n")
  const commands = read("pa-types/src/slash_commands.rs")
  const registry = read("pa-cli/src/command_registry.rs")
  const anchors = (lines, pattern) => lines.flatMap((line, i) => pattern.test(line) ? [i + 1] : [])
  assert.deepEqual(slash.map(row => row[4]), anchors(commands, /BuiltinSlashCommand \{ name:/))
  assert.deepEqual(cli.map(row => row[4]), anchors(registry, /CommandSpec::new\(/))
  for (const [usage, , , , line] of slash) {
    const [name, ...aliases] = usage.split(" · ").map(entry => entry.split(" ")[0].slice(1))
    assert.ok(commands[line - 1].includes('name: "' + name + '"'), usage)
    for (const alias of aliases) assert.ok(commands[line - 1].includes('"' + alias + '"'), alias)
  }
  for (const [usage, , , , line] of cli) {
    const spec = registry.slice(line - 1, line + 5).join(" ")
    const names = spec.match(/CommandSpec::new\(\s*&\[(.*?)\]/)?.[1]
    assert.ok(names, usage)
    const path = JSON.parse("[" + names + "]").join(" ")
    assert.ok(usage === path || usage.startsWith(path + " "), usage)
    if (!usage.includes("（命令组）")) assert.ok(spec.includes(usage.split(" · ")[0]), usage)
  }
  assert.equal(new Set(flags.map(row => row[4])).size, flags.length)
  for (const [usage, , , , line] of flags) {
    assert.ok(registry[line - 1].includes(usage.split(" · ")[0]), usage)
  }
})
