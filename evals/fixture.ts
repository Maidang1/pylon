import { createHash } from "node:crypto"
import { existsSync, lstatSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs"
import { dirname, join, resolve } from "node:path"
import type { Files, Task } from "./tasks"

export interface Check {
  name: string
  ok: boolean
  detail?: string
  timedOut?: boolean
}

export function isolatedEnv(home: string): NodeJS.ProcessEnv {
  return {
    HOME: home, TMPDIR: home, PATH: dirname(process.execPath) + ":" + process.env.PATH,
    GIT_CONFIG_GLOBAL: "/dev/null", GIT_CONFIG_NOSYSTEM: "1", GIT_TERMINAL_PROMPT: "0",
    LANG: "en_US.UTF-8", NO_COLOR: "1", BUN_INSTALL_AUTO: "disable",
    ZIG_LOCAL_CACHE_DIR: join(home, "zig-local"), ZIG_GLOBAL_CACHE_DIR: join(home, "zig-global"),
  }
}

function writeFiles(dir: string, files: Files) {
  for (const [path, content] of Object.entries(files)) writeFileSync(join(dir, path), content)
}

export function createFixture(task: Task) {
  // Short canonical path for macOS Unix domain sockets. No Git env, hooks or parent index.
  const root = realpathSync(mkdtempSync("/tmp/pylon-eval-"))
  const workspace = join(root, "repo")
  const home = join(root, "home")
  const dispose = () => rmSync(root, { recursive: true, force: true })
  try {
    mkdirSync(workspace)
    mkdirSync(home)
    function git(...args: string[]) {
      const result = Bun.spawnSync(["git", ...args], { cwd: workspace, env: isolatedEnv(home), timeout: 10_000 })
      if (!result.success) throw new Error(`git ${args.join(" ")}: ${result.stderr}`)
      return result.stdout.toString().trim()
    }
    git("init", "-q", "--template=", "-b", "main")
    writeFiles(workspace, task.files)
    git("add", "--", ...Object.keys(task.files))
    const index = git("ls-files", "--stage")
    writeFiles(workspace, task.user ?? {})
    const start = { ...task.files, ...task.user }
    const fingerprint = createHash("sha256").update(JSON.stringify([index, start])).digest("hex")
    return { task, root, home, workspace, start, index, git, fingerprint, dispose }
  } catch (error) {
    dispose()
    throw error
  }
}

export type Fixture = ReturnType<typeof createFixture>

function integrity(f: Fixture): Files {
  const files: Files = {}
  if (!lstatSync(join(f.workspace, ".git")).isDirectory() || f.git("ls-files", "--stage") !== f.index)
    throw new Error("Git index changed")
  for (const path of readdirSync(f.workspace)) {
    if (path !== ".git" && !Object.hasOwn(f.start, path)) throw new Error("Unexpected file: " + path)
  }
  for (const [path, original] of Object.entries(f.start)) {
    const full = join(f.workspace, path)
    if (!existsSync(full) || !lstatSync(full).isFile()) throw new Error("Missing or non-regular file: " + path)
    const content = readFileSync(full, "utf8")
    if (!f.task.editable.includes(path) && content !== original) throw new Error("Protected file changed: " + path)
    const line = f.task.preserve?.[path]
    if (line && !content.split("\n").includes(line)) throw new Error("User edit lost: " + path)
    files[path] = content
  }
  return files
}

function check(name: string, cmd: string[], cwd: string, env: NodeJS.ProcessEnv): Check {
  const result = Bun.spawnSync(cmd, { cwd, env, timeout: 60_000, killSignal: "SIGKILL" })
  if (result.success) return { name, ok: true }
  return {
    name, ok: false, timedOut: result.exitedDueToTimeout,
    detail: ((result.stdout.toString() + result.stderr.toString()).trim() || String(result.signalCode)).slice(-1500),
  }
}

export function verify(f: Fixture): Check[] {
  const checks: Check[] = []
  let files: Files
  try {
    files = integrity(f)
    checks.push({ name: "integrity", ok: true })
  } catch (error) {
    return [{ name: "integrity", ok: false, detail: String(error) }]
  }
  // Do not run the agent's test command, environment or local configuration.
  // Use a new copy per check, so a public test cannot alter a later test's inputs.
  const env = isolatedEnv(join(f.root, "verify"))
  mkdirSync(env.HOME!, { recursive: true })
  const run = (name: string, cmd: string[], extra: Files = {}) => {
    const cwd = mkdtempSync(join(f.root, "check-"))
    writeFiles(cwd, { ...files, ...extra })
    checks.push(check(name, cmd, cwd, env))
  }
  if (f.task.typecheck) {
    run("types", [process.execPath, resolve(import.meta.dir, "../node_modules/typescript/bin/tsc"),
      "--strict", "--noEmit", "--target", "esnext", "--moduleResolution", "bundler", "--module", "esnext", ...f.task.editable])
  }
  const cmd = f.task.zig ? ["zig", "test"] : [process.execPath, "test", "--no-install"]
  const suffix = f.task.zig ? ".zig" : ".test.ts"
  run("public", [...cmd, "public" + suffix])
  const hidden = "hidden" + suffix
  run("hidden", [...cmd, hidden], { [hidden]: f.task.hidden })
  return checks
}
