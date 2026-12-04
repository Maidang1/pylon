import { chmodSync, copyFileSync, mkdirSync, writeFileSync } from "node:fs"
import { join, resolve } from "node:path"
import { execFileSync } from "node:child_process"

const [version, binariesDir, outputDir] = process.argv.slice(2)
if (!version || !binariesDir || !outputDir) {
  throw new Error("Usage: node scripts/npm/pack.mjs <version> <binaries-dir> <output-dir>")
}

const targets = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]
const name = "@madinah/pylon-agent"
const metadata = {
  version,
  repository: { type: "git", url: "git+https://github.com/Maidang1/pylon.git" },
  publishConfig: { access: "public" },
}
const tarballsDir = resolve(outputDir, "tarballs")
const packagesDir = resolve(outputDir, "packages")
mkdirSync(tarballsDir, { recursive: true })

function pack(directory, manifest) {
  writeFileSync(join(directory, "package.json"), `${JSON.stringify(manifest, null, 2)}\n`)
  execFileSync("npm", ["pack", directory, "--pack-destination", tarballsDir], { stdio: "inherit" })
}

for (const target of targets) {
  const [os, cpu] = target.split("-")
  const directory = join(packagesDir, target)
  const binary = join(directory, "bin", "pylon-agent")
  mkdirSync(join(directory, "bin"), { recursive: true })
  copyFileSync(join(binariesDir, `pylon-agent-${target}`), binary)
  chmodSync(binary, 0o755)
  pack(directory, {
    ...metadata,
    name: `${name}-${target}`,
    description: `Pylon Agent binary for ${os} ${cpu}`,
    os: [os],
    cpu: [cpu],
    ...(os === "linux" ? { libc: ["glibc"] } : {}),
    files: ["bin/pylon-agent"],
  })
}

const cliDir = join(packagesDir, "cli")
mkdirSync(cliDir, { recursive: true })
copyFileSync(new URL("./cli.cjs", import.meta.url), join(cliDir, "cli.cjs"))
chmodSync(join(cliDir, "cli.cjs"), 0o755)
copyFileSync(new URL("../../README.md", import.meta.url), join(cliDir, "README.md"))
pack(cliDir, {
  ...metadata,
  name,
  description: "A local coding agent with a terminal UI",
  bin: { "pylon-agent": "cli.cjs" },
  files: ["cli.cjs"],
  optionalDependencies: Object.fromEntries(targets.map((target) => [`${name}-${target}`, version])),
})
