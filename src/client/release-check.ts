import { getPylonVersion } from "./embedded-runtime"

const version = /^v?\d+\.\d+\.\d+(?:-[\w.-]+)?(?:\+[\w.-]+)?$/

export function describeRelease(current: string, latest: string): string {
  if (!version.test(current) || /(?:-\d+-g[0-9a-f]+(?:-dirty)?|-dirty)$/i.test(current)) return "Local development build"
  const order = Bun.semver.order(current, latest)
  if (order === 0) return "Up to date"
  return order < 0 ? "Update available" : "Current version is ahead of npm latest"
}

export function checkNpmRelease(): void {
  const result = Bun.spawnSync(["npm", "view", "@madinah/pylon-agent@latest", "version", "--json"], { stdout: "pipe", stderr: "pipe" })
  if (result.exitCode !== 0) throw new Error(`npm version lookup failed: ${result.stderr.toString().trim() || "exit " + result.exitCode}`)
  const latest = JSON.parse(result.stdout.toString()) as unknown
  if (typeof latest !== "string" || !version.test(latest)) throw new Error("npm returned an invalid release version")
  const current = getPylonVersion()
  console.log(`Current: ${current}\nnpm latest: ${latest}\n${describeRelease(current, latest)}`)
}
