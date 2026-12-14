import assert from "node:assert/strict"
import { existsSync, readFileSync } from "node:fs"
import test from "node:test"
import { configuration } from "../src/configuration/catalog.ts"
import { commandGuide, featureGuides } from "../src/configuration/guides.ts"
import { cli, flags, slash } from "../src/pages/parity-commands.ts"

const root = new URL("../../", import.meta.url)
const guides = ["clients", "factory", "goals", "models", "sessions", "workspace"]

test("configuration entries include valid examples and existing evidence", () => {
  assert.equal(new Set(configuration.map(item => item.id)).size, configuration.length)
  for (const item of configuration) {
    for (const key of ["id", "title", "purpose", "location", "activation", "implementation", "example"]) {
      assert.ok(item[key]?.trim(), `${item.id}.${key}`)
    }
    assert.ok(guides.includes(item.guide), item.id)
    assert.ok(item.sources.length && item.fields.length, item.id)
    assert.equal(new Set(item.fields.map(field => field.name)).size, item.fields.length, item.id)
    for (const field of item.fields) {
      assert.ok(field.name && field.value && field.description, item.id)
    }
    for (const path of item.sources) assert.ok(existsSync(new URL(path, root)), path)
    if (item.format === "json") assert.doesNotThrow(() => JSON.parse(item.example), item.id)
  }
})

test("every parity feature and command has a valid workflow", () => {
  const source = readFileSync(new URL("site/src/pages/Parity.tsx", root), "utf8")
  const names = Array.from(source.matchAll(/name: "([^"]+)", status:/g), match => match[1])
  assert.ok(names.length > 0)
  assert.deepEqual(Object.keys(featureGuides).sort(), names.sort())
  for (const guide of Object.values(featureGuides)) assert.ok(guides.includes(guide), guide)
  for (const [entry] of [...slash, ...cli, ...flags]) assert.ok(guides.includes(commandGuide(entry)), entry)
  for (const guide of guides) assert.ok(existsSync(new URL(`site/src/workflows/${guide}.tsx`, root)), guide)
})

test("command links follow the command rather than words in its arguments", () => {
  for (const [entry, guide] of [
    ["/new [--name name] [prompt]", "sessions"],
    ["/traces [login|upload]", "workspace"],
    ["mcp add NAME [--oauth]", "workspace"],
    ["prompt [--model ID]", "workspace"],
    ["--a2a-max-contexts <n>", "clients"],
    ["--subagent-effort <level>", "factory"],
    ["--autonomous-gate <command>", "goals"],
    ["/settings", "models"],
    ["config", "workspace"],
    ["--api-key <key>", "models"],
    ["-c, --continue", "sessions"],
    ["--no-themes", "sessions"],
    ["attach <agent>", "clients"],
  ]) assert.equal(commandGuide(entry), guide, entry)
})
