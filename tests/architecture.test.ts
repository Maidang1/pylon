import { expect, test } from "bun:test"
import { readdirSync, readFileSync } from "node:fs"
import { dirname, join, relative, resolve, sep } from "node:path"

const root = resolve(import.meta.dir, "../zig")

function sources(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap(entry => {
    const path = join(dir, entry.name)
    return entry.isDirectory() ? sources(path) : path.endsWith(".zig") ? [path] : []
  })
}

function dependencies(source: string): string[] {
  const imports = readFileSync(source, "utf8").matchAll(/@(?:import|embedFile)\("([^"]+)"\)/g)
  return Array.from(imports, match => match[1]!)
    .filter(path => path.includes(".") || path.includes("/"))
    .map(path => resolve(dirname(source), path))
}

test("native modules import only their layer and its dependencies", () => {
  const allowed: Record<string, string[]> = {
    core: ["core"],
    engine: ["core", "engine"],
    daemon: ["core", "engine", "daemon"],
    clients: ["core", "clients"],
  }
  const violations: string[] = []
  for (const [layer, allowedLayers] of Object.entries(allowed)) {
    for (const source of sources(join(root, layer))) {
      const relativeSource = relative(root, source)
      for (const path of dependencies(source)) {
        const target = relative(root, path)
        if (!allowedLayers.includes(target.split(sep)[0]!)) violations.push(relativeSource + " -> " + target)
        if (relativeSource.startsWith("engine/session/") && /^engine\/(kernel|agent)\//.test(target)) {
          violations.push(relativeSource + " -> " + target)
        }
      }
    }
  }
  expect(violations).toEqual([])
})

test("Session and Runtime can be used without engine agent and kernel implementations", () => {
  const seen = new Set<string>()
  function visit(source: string, chain: string[]) {
    if (seen.has(source)) return
    seen.add(source)
    const path = relative(root, source)
    const route = [...chain, path]
    expect(path, route.join(" -> ")).not.toMatch(/^engine\/(agent|kernel)\//)
    for (const target of dependencies(source)) {
      if (target.endsWith(".zig")) visit(target, route)
    }
  }
  visit(join(root, "engine/session/session.zig"), [])
  visit(join(root, "engine/runtime.zig"), [])
})
