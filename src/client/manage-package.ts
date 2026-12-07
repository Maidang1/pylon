import { createHash } from "node:crypto"
import {
  cpSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, readlinkSync, realpathSync,
  renameSync, rmSync, statSync, symlinkSync, unlinkSync,
} from "node:fs"
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from "node:path"
import { isObject, readObject, withManagementLock, writeObject } from "./manage-store"

export const PACKAGE_HELP = `Usage:
  pylon-agent package install <local-path> [--local]
  pylon-agent package list [--local]
  pylon-agent package update [local-path] [--local]
  pylon-agent package remove <local-path> [--local]

Use --local to manage packages in the current workspace's .pylon directory.
Without --local these commands manage user packages under PYLON_HOME.
Install a directory containing skills/<name>/SKILL.md or prompts/<name>.md.
A single skill directory or Markdown prompt file also works. Update copies fresh content
from the original local path. List shows the paths to use for update and remove.`

type Resource = { path: string; source: string }
type Receipt = { source: string; resources: string[]; hashes?: Record<string, unknown> }

// Keep the package ID stable across equivalent paths, including after a source was removed.
function canonicalPath(path: string): string {
  try {
    return realpathSync(path)
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error
    return join(canonicalPath(dirname(path)), basename(path))
  }
}

function packageDir(home: string, source: string) {
  return join(home, "packages", createHash("sha256").update(source).digest("hex"))
}

function validResource(path: unknown): path is string {
  if (typeof path !== "string") return false
  const [kind, name, extra] = path.split("/")
  if (!name || extra !== undefined || name === "." || name === "..") return false
  return kind === "skills" || (kind === "prompts" && name.endsWith(".md"))
}

function receipt(directory: string): Receipt {
  const value = readObject(join(directory, "receipt.json"))
  if (typeof value.source !== "string" || !Array.isArray(value.resources) || !value.resources.every(validResource)) {
    throw new Error(`Invalid package receipt in ${directory}`)
  }
  return { source: value.source, resources: value.resources, hashes: isObject(value.hashes) ? value.hashes : undefined }
}

function listPackages(home: string): Receipt[] {
  const root = join(home, "packages")
  if (!statSync(root, { throwIfNoEntry: false })) return []
  return readdirSync(root, { withFileTypes: true })
    .filter(entry => entry.isDirectory() && /^[a-f0-9]{64}$/.test(entry.name))
    .map(entry => receipt(join(root, entry.name)))
    .sort((a, b) => a.source.localeCompare(b.source))
}

function collect(source: string): Resource[] {
  const stat = statSync(source, { throwIfNoEntry: false })
  if (!stat) throw new Error(`Local package source was not found: ${source}`)
  const resources: Resource[] = []
  function add(kind: "skills" | "prompts", file: string) {
    const path = join(kind, basename(file))
    if (!validResource(path)) throw new Error(`Unsupported capability filename: ${file}`)
    resources.push({ path, source: file })
  }

  if (stat.isFile() && source.endsWith(".md")) {
    if (basename(source) === "SKILL.md") add("skills", dirname(source))
    else add("prompts", source)
  } else if (stat.isDirectory()) {
    if (statSync(join(source, "SKILL.md"), { throwIfNoEntry: false })?.isFile()) {
      add("skills", source)
    } else {
      for (const kind of ["skills", "prompts"] as const) {
        const root = join(source, kind)
        if (!statSync(root, { throwIfNoEntry: false })) continue
        for (const name of readdirSync(root).sort()) {
          const path = join(root, name)
          const file = statSync(path)
          if (kind === "prompts" && file.isFile() && name.endsWith(".md")) add(kind, path)
          if (kind === "skills" && file.isDirectory() && statSync(join(path, "SKILL.md"), { throwIfNoEntry: false })?.isFile()) add(kind, path)
        }
      }
    }
  }
  if (!resources.length) throw new Error(`No supported skills or Markdown prompts in ${source}`)
  return resources
}

// Only unlink entries that still point at this package. A user may have replaced a link.
function linkState(link: string, target: string): "owned" | "absent" | "other" {
  const stat = lstatSync(link, { throwIfNoEntry: false })
  if (!stat) return "absent"
  return stat.isSymbolicLink() && resolve(dirname(link), readlinkSync(link)) === target ? "owned" : "other"
}

// Hash package content, including new user files under a linked skill directory.
// A changed project resource stays in the workspace on uninstall.
function contentHash(path: string): string {
  const hash = createHash("sha256")
  function visit(file: string) {
    const info = lstatSync(file)
    const name = relative(path, file)
    if (info.isDirectory()) {
      hash.update(JSON.stringify(["directory", name]))
      for (const child of readdirSync(file).sort()) visit(join(file, child))
    } else if (info.isSymbolicLink()) {
      hash.update(JSON.stringify(["link", name, readlinkSync(file)]))
    } else if (info.isFile()) {
      hash.update(JSON.stringify(["file", name, Boolean(info.mode & 0o111), info.size]))
      hash.update(readFileSync(file))
    } else throw new Error(`Unsupported file in package: ${file}`)
  }
  visit(path)
  return hash.digest("hex")
}

function changePackage(home: string, source: string, action: "install" | "update" | "remove", project?: string): string {
  const installed = packageDir(home, source)
  const previous = statSync(installed, { throwIfNoEntry: false }) ? receipt(installed) : undefined
  if (previous && action === "install") throw new Error(`Already installed: ${source}. Use 'pylon-agent package update${project ? " --local" : ""}'.`)
  if (!previous && action !== "install") throw new Error(`Package is not installed: ${source}`)

  const resources = action === "remove" ? [] : collect(project ? resolve(project, source) : source)
  const next = resources.map(resource => resource.path)
  const old = new Set(previous?.resources)
  const added: string[] = []
  const removed: string[] = []
  const kept: string[] = []
  const detached: string[] = []
  for (const path of new Set([...next, ...old])) {
    const link = join(home, path)
    const target = join(installed, path)
    const state = linkState(link, target)
    if (project && state === "owned" && previous?.hashes?.[path] && lstatSync(target, { throwIfNoEntry: false }) &&
      contentHash(target) !== previous.hashes[path]) {
      if (next.includes(path)) throw new Error(`Locally edited capability at ${link}. Uninstall this package with --local to retain the edited copy as a project file.`)
      detached.push(path)
      continue
    }
    if (next.includes(path)) {
      if (state === "other" || (state === "owned" && !old.has(path))) throw new Error(`Capability already exists: ${link}`)
      if (state === "absent") added.push(path)
    } else if (state === "owned") removed.push(path)
    else if (state === "other") kept.push(link)
  }

  // Keep the old snapshot until all public links have been reconciled.
  mkdirSync(dirname(installed), { recursive: true })
  const temp = mkdtempSync(join(dirname(installed), ".change-"))
  const stage = join(temp, "new")
  const backup = join(temp, "old")
  const undo: (() => void)[] = []
  let cleanup = true
  try {
    if (action !== "remove") {
      const hashes: Record<string, string> = {}
      for (const resource of resources) {
        const destination = join(stage, resource.path)
        mkdirSync(dirname(destination), { recursive: true })
        if (resource.source === project) {
          // A workspace with its own SKILL.md can install itself. Its package store is inside it.
          mkdirSync(destination)
          for (const name of readdirSync(project)) {
            if (name !== ".pylon" && name !== ".git") {
              cpSync(join(project, name), join(destination, name), { recursive: true, dereference: true })
            }
          }
        } else cpSync(resource.source, destination, { recursive: true, dereference: true })
        if (project) hashes[resource.path] = contentHash(destination)
      }
      writeObject(join(stage, "receipt.json"), { source, resources: next, hashes: project ? hashes : undefined })
    }
    if (previous) {
      renameSync(installed, backup)
      undo.push(() => renameSync(backup, installed))
    }
    if (action !== "remove") {
      renameSync(stage, installed)
      undo.push(() => renameSync(installed, stage))
    }
    for (const path of added) {
      const link = join(home, path)
      mkdirSync(dirname(link), { recursive: true })
      const target = join(installed, path)
      symlinkSync(project ? relative(dirname(link), target) : target, link)
      undo.push(() => unlinkSync(link))
    }
    for (const path of [...removed, ...detached]) {
      const link = join(home, path)
      const originalTarget = readlinkSync(link)
      unlinkSync(link)
      undo.push(() => symlinkSync(originalTarget, link))
      if (detached.includes(path)) {
        const saved = join(backup, path)
        renameSync(saved, link)
        undo.push(() => renameSync(link, saved))
        kept.push(link)
      }
    }
  } catch (error) {
    try {
      for (const restore of undo.reverse()) restore()
    } catch (rollbackError) {
      cleanup = false
      throw new Error(`Package change failed (${error}); could not restore previous state (${rollbackError}). Files retained at ${temp}.`)
    }
    throw error
  } finally {
    if (cleanup) rmSync(temp, { recursive: true, force: true })
  }
  const verb = { install: "Installed", update: "Updated", remove: "Removed" }[action]
  return [`${verb} ${source}`, ...kept.map(link => `Kept locally replaced entry ${link}`)].join("\n")
}

export function managePackage(homeDir: string, argv: string[], workspaceDir = process.cwd()): string {
  const local = argv.includes("--local")
  const args = argv.filter(arg => arg !== "--local")
  if (argv.length - args.length > 1) throw new Error(PACKAGE_HELP)
  const [action, input] = args
  const project = local ? canonicalPath(resolve(workspaceDir)) : undefined
  const userHome = canonicalPath(resolve(homeDir))
  const home = project ? join(project, ".pylon") : userHome
  if (project) {
    // Never install project run.py into a directory scanned as personal skills.
    if (home === userHome) throw new Error("The project .pylon directory is also PYLON_HOME. Use a separate workspace.")
    for (const dir of [home, join(home, "packages"), join(home, "skills"), join(home, "prompts")]) {
      if (canonicalPath(dir) !== dir) throw new Error(`Project package directory must not be a symlink: ${dir}`)
    }
  }
  if (action === "list" && args.length === 1) {
    return listPackages(home).map(item => [item.source, ...item.resources.map(path => `  ${path}`)].join("\n")).join("\n") || "No installed capability packages."
  }
  if (action === "update" && args.length === 1) {
    return withManagementLock(home, () => {
      const messages: string[] = []
      const errors: string[] = []
      for (const { source } of listPackages(home)) {
        try {
          messages.push(changePackage(home, source, action, project))
        } catch (error) {
          errors.push(`${source}: ${error instanceof Error ? error.message : error}`)
        }
      }
      if (errors.length) throw new Error([...messages, ...errors].join("\n"))
      return messages.join("\n") || "No installed capability packages."
    })
  }
  if (!input || input.startsWith("-") || args.length !== 2 ||
    (action !== "install" && action !== "update" && action !== "remove")) throw new Error(PACKAGE_HELP)
  if (/^(npm:|git:|git@|[a-z]+:\/\/)/i.test(input)) throw new Error("Provide a local filesystem path for this package.")
  const absolute = canonicalPath(resolve(workspaceDir, input))
  const rel = project ? relative(project, absolute) : undefined
  // Only sources carried with the workspace move with it.
  const source = rel !== undefined && rel !== ".." && !rel.startsWith(".." + sep) && !isAbsolute(rel)
    ? "." + (rel ? sep + rel : "") : absolute
  return withManagementLock(home, () => changePackage(home, source, action, project))
}
