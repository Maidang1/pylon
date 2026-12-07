import { execFile } from "node:child_process"
import { promisify } from "node:util"
import { createHash } from "node:crypto"
import { resolve, join } from "node:path"
import { mkdir, readdir, realpath } from "node:fs/promises"

const exec = promisify(execFile)

async function git(cwd: string, args: string[], allowDifferences = false): Promise<string> {
  try {
    return (await exec("git", ["-c", "color.ui=false", ...args], { cwd, maxBuffer: 8 * 1024 * 1024 })).stdout
  } catch (err) {
    const failure = err as Error & { code?: number; stdout?: string; stderr?: string }
    if (allowDifferences && failure.code === 1) return failure.stdout ?? ""
    throw new Error(failure.stderr?.trim() || failure.message)
  }
}

/** Paths relative to the workspace, respecting gitignore, also outside Git repositories. */
export async function workspaceFiles(cwd: string): Promise<string[]> {
  if (Bun.which("rg")) {
    try {
      const result = await exec("rg", ["--files", "--hidden", "--null", "-g", "!.git"], { cwd, maxBuffer: 16 * 1024 * 1024 })
      return result.stdout.split("\0").filter(Boolean).sort()
    } catch (err) {
      if ((err as { code?: number }).code === 1) return []
      throw err
    }
  }
  if (Bun.which("git") && await git(cwd, ["rev-parse", "--is-inside-work-tree"]).catch(() => "") === "true\n") {
    return (await git(cwd, ["ls-files", "--cached", "--others", "--exclude-standard", "-z", "--", "."])).split("\0").filter(Boolean).sort()
  }
  return (await readdir(cwd, { withFileTypes: true })).filter(entry => entry.isFile()).map(entry => entry.name).sort()
}

export async function workspaceDiff(cwd: string): Promise<string> {
  await git(cwd, ["rev-parse", "--is-inside-work-tree"])
  const options = ["diff", "--no-ext-diff", "--no-textconv", "--relative"]
  const staged = await git(cwd, [...options, "--cached", "--", "."])
  const unstaged = await git(cwd, [...options, "--", "."])
  const parts: string[] = []
  if (staged) parts.push("Staged changes\n" + staged)
  if (unstaged) parts.push("Unstaged changes\n" + unstaged)
  const others = await git(cwd, ["ls-files", "--others", "--exclude-standard", "-z", "--", "."])
  if (others) parts.push("Untracked files\n")
  for (const path of others.split("\0").filter(Boolean)) {
    parts.push(await git(cwd, ["diff", "--no-index", "--no-ext-diff", "--no-textconv", "--", "/dev/null", path], true))
  }
  return parts.join("")
}

/** A named checkout lives outside the source tree. Git owns its contents and branch. */
export async function namedWorktree(cwd: string, home: string, name: string): Promise<string> {
  if (!/^[a-zA-Z0-9][a-zA-Z0-9_-]*$/.test(name)) throw new Error("Worktree name must use letters, digits, '-' or '_'.")
  const common = (await git(cwd, ["rev-parse", "--path-format=absolute", "--git-common-dir"])).trimEnd()
  const key = createHash("sha256").update(await realpath(common)).digest("hex").slice(0, 16)
  const parent = resolve(home, "worktrees", key)
  await mkdir(parent, { recursive: true })
  const target = join(await realpath(parent), name)
  const worktrees = await git(cwd, ["worktree", "list", "--porcelain", "-z"])
  if (!worktrees.split("\0").includes("worktree " + target)) {
    await git(cwd, ["worktree", "add", "-b", "pylon/" + name, target, "HEAD"])
  }
  return target
}
