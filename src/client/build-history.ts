/** Read the application's own checkout when developing, or when assembling a release. */
export function readBuildHistory(repoRoot: string): string {
  if (!Bun.which("git")) return ""
  const log = Bun.spawnSync(["git", "log", "-20", "--format=%h  %s"], {
    cwd: repoRoot, stdout: "pipe", stderr: "ignore",
  })
  return log.exitCode === 0 ? log.stdout.toString().trim() : ""
}
