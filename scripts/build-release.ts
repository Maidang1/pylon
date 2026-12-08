import { createHash } from "node:crypto"
import { chmodSync, copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs"
import { dirname, join, relative, resolve, sep } from "node:path"

// Retain release-script aliases alongside the Zig 0.17.1 optimization modes.
const optimizeModes = new Map<string, string>([
  ["ReleaseSafe", "safe"], ["release-safe", "safe"], ["safe", "safe"],
  ["ReleaseFast", "fast"], ["release-fast", "fast"], ["fast", "fast"],
  ["Debug", "debug"], ["debug", "debug"], ["small", "small"],
])

interface BuildOptions {
  version: string
  outfile: string
  optimize: string
  skipZig: boolean
}

function defaultVersion(repoRoot: string): string {
  const envVersion = process.env.PYLON_VERSION?.trim()
  if (envVersion) return envVersion
  const git = Bun.spawnSync(["git", "describe", "--tags", "--always", "--dirty"], {
    cwd: repoRoot,
    stdout: "pipe",
    stderr: "pipe",
  })
  if (git.exitCode === 0) {
    const out = Buffer.from(git.stdout).toString("utf8").trim()
    if (out) return out
  }
  return "dev"
}

function parseArgs(argv: string[], repoRoot: string): BuildOptions {
  let version = ""
  let outfile = "dist/pylon-agent"
  let optimize = "safe"
  let skipZig = false

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === "--version") {
      const next = argv[++i]
      if (!next) throw new Error("--version requires a value")
      version = next
    } else if (arg === "--outfile") {
      const next = argv[++i]
      if (!next) throw new Error("--outfile requires a value")
      outfile = next
    } else if (arg === "--optimize") {
      const next = argv[++i]
      const mode = next && optimizeModes.get(next)
      if (!mode) {
        throw new Error(`Invalid --optimize mode: ${String(next)}`)
      }
      optimize = mode
    } else if (arg === "--skip-zig") {
      skipZig = true
    } else {
      throw new Error(`Unknown option: ${arg}`)
    }
  }

  return {
    version: version || defaultVersion(repoRoot),
    outfile,
    optimize,
    skipZig,
  }
}

function collectPythonFiles(rootDir: string, curDir = rootDir): string[] {
  const results: string[] = []
  for (const entry of readdirSync(curDir, { withFileTypes: true })) {
    if (entry.name === "__pycache__" || entry.name.endsWith(".pyc")) continue
    const fullPath = join(curDir, entry.name)
    if (entry.isDirectory()) {
      results.push(...collectPythonFiles(rootDir, fullPath))
    } else if (entry.isFile() && entry.name.endsWith(".py")) {
      const relPath = relative(rootDir, fullPath).split(sep).join("/")
      results.push(relPath)
    }
  }
  return results.sort()
}

// Zig strings use \xNN byte escapes, not JSON's \uNNNN escapes. Preserve
// arbitrary UTF-8 commit subjects, paths and versions without generating code.
function zigString(value: string): string {
  let encoded = '"'
  for (const byte of Buffer.from(value, "utf8")) {
    if (byte === 0x22) encoded += '\\"'
    else if (byte === 0x5c) encoded += "\\\\"
    else if (byte >= 0x20 && byte <= 0x7e) encoded += String.fromCharCode(byte)
    else encoded += `\\x${byte.toString(16).padStart(2, "0")}`
  }
  return encoded + '"'
}

function readBuildHistory(repoRoot: string): string {
  if (!Bun.which("git")) return ""
  const log = Bun.spawnSync(["git", "log", "-20", "--format=%h  %s"], {
    cwd: repoRoot, stdout: "pipe", stderr: "ignore",
  })
  return log.exitCode === 0 ? log.stdout.toString().trim() : ""
}

function main(): void {
  const repoRoot = resolve(import.meta.dir, "..")
  const opts = parseArgs(process.argv.slice(2), repoRoot)

  const zigDir = resolve(repoRoot, "zig")
  if (!opts.skipZig) {
    for (const command of [
      ["bash", "../scripts/prepare-opentui.sh"],
      ["zig", "build", "-Dcpu=baseline", `-Doptimize=${opts.optimize}`],
    ]) {
      const result = Bun.spawnSync(command, { cwd: zigDir, stdio: ["inherit", "inherit", "inherit"] })
      if (result.exitCode !== 0) process.exit(result.exitCode || 1)
    }
  }

  const daemonPath = resolve(zigDir, "zig-out/bin/pylond")
  const tuiPath = resolve(zigDir, "zig-out/bin/pylon-tui")
  for (const binary of [daemonPath, tuiPath]) {
    if (!existsSync(binary)) throw new Error(`Expected native binary at ${binary}`)
  }

  const pyRoot = resolve(repoRoot, "python/ptc_worker")
  const pythonRelPaths = collectPythonFiles(pyRoot)
  if (!pythonRelPaths.includes("runtime.py")) {
    throw new Error(`Expected runtime.py inside ${pyRoot}`)
  }

  const hash = createHash("sha256")
  hash.update(readFileSync(daemonPath))
  hash.update(readFileSync(tuiPath))
  for (const relPath of pythonRelPaths) {
    hash.update(relPath)
    hash.update("\0")
    hash.update(readFileSync(join(pyRoot, relPath)))
  }
  const buildId = hash.digest("hex").slice(0, 16)

  const cacheDir = resolve(repoRoot, "node_modules/.cache/pylon-build")
  mkdirSync(cacheDir, { recursive: true })
  const generatedManifestPath = join(cacheDir, "embedded-assets.generated.zig")
  const assets = [
    { path: "pylond", source: daemonPath, executable: true },
    { path: "pylon-tui", source: tuiPath, executable: true },
    ...pythonRelPaths.map(relPath => ({
      path: `python/ptc_worker/${relPath}`, source: join(pyRoot, relPath), executable: false,
    })),
  ]
  // @embedFile cannot reach outside its module root. Keep an explicit snapshot
  // beside the generated manifest; Bun is used only to assemble build inputs.
  for (const asset of assets) {
    const dest = join(cacheDir, "assets", asset.path)
    mkdirSync(dirname(dest), { recursive: true })
    copyFileSync(asset.source, dest)
  }
  const lines = [
    "// Generated by scripts/build-release.ts. Do not edit.",
    `pub const version: []const u8 = ${zigString(opts.version)};`,
    `pub const history: []const u8 = ${zigString(readBuildHistory(repoRoot))};`,
    `pub const build_id: []const u8 = ${zigString(buildId)};`,
    "pub const File = struct { path: []const u8, data: []const u8, executable: bool = false };",
    "pub const files: []const File = &.{",
    ...assets.map(asset => `    .{ .path = ${zigString(asset.path)}, .data = @embedFile(${zigString(`assets/${asset.path}`)}), .executable = ${asset.executable} },`),
    "};",
    "",
  ]
  writeFileSync(generatedManifestPath, lines.join("\n"), "utf8")

  // --skip-zig reuses the daemon/TUI payloads, but the launcher must always be
  // recompiled so its embedded bytes, version and build ID match this release.
  const result = Bun.spawnSync([
    "zig", "build", "cli", "-Dcli-only=true", "-Dcpu=baseline", `-Doptimize=${opts.optimize}`,
    `-Dembedded-assets=${generatedManifestPath}`, "--prefix", join(cacheDir, "native"),
  ], { cwd: zigDir, stdio: ["inherit", "inherit", "inherit"] })
  if (result.exitCode !== 0) process.exit(result.exitCode || 1)

  const outPath = resolve(repoRoot, opts.outfile)
  const launcher = join(cacheDir, "native/bin/pylon-agent")
  mkdirSync(dirname(outPath), { recursive: true })
  if (outPath !== launcher) copyFileSync(launcher, outPath)
  chmodSync(outPath, 0o755)

  const sizeMb = (statSync(outPath).size / (1024 * 1024)).toFixed(1)
  console.log(
    `Built ${outPath} (${sizeMb} MB, version=${opts.version}, buildId=${buildId}, pyFiles=${pythonRelPaths.length})`,
  )
}

main()
