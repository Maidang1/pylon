import { readBuildHistory } from "../src/client/build-history"
import { createHash } from "node:crypto"
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs"
import { dirname, join, relative, resolve, sep } from "node:path"

type OptimizeMode = "ReleaseSafe" | "ReleaseFast" | "Debug"

interface BuildOptions {
  version: string
  outfile: string
  optimize: OptimizeMode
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
  let optimize: OptimizeMode = "ReleaseSafe"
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
      if (next !== "ReleaseSafe" && next !== "ReleaseFast" && next !== "Debug") {
        throw new Error(`Invalid --optimize mode: ${String(next)}`)
      }
      optimize = next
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

async function main(): Promise<void> {
  const repoRoot = resolve(import.meta.dir, "..")
  const opts = parseArgs(process.argv.slice(2), repoRoot)

  const zigDir = resolve(repoRoot, "zig")
  if (!opts.skipZig) {
    const zigBuild = Bun.spawnSync(["zig", "build", "-Dcpu=baseline", `-Doptimize=${opts.optimize}`], {
      cwd: zigDir,
      stdin: "inherit",
      stdout: "inherit",
      stderr: "inherit",
    })
    if (zigBuild.exitCode !== 0) {
      process.exit(zigBuild.exitCode || 1)
    }
  }

  const daemonPath = resolve(zigDir, "zig-out/bin/pylond")
  if (!existsSync(daemonPath)) {
    throw new Error(`Expected pylond binary at ${daemonPath}`)
  }

  const pyRoot = resolve(repoRoot, "python/ptc_worker")
  const pythonRelPaths = collectPythonFiles(pyRoot)
  if (!pythonRelPaths.includes("runtime.py")) {
    throw new Error(`Expected runtime.py inside ${pyRoot}`)
  }

  const hash = createHash("sha256")
  hash.update(readFileSync(daemonPath))
  for (const relPath of pythonRelPaths) {
    hash.update(relPath)
    hash.update("\0")
    hash.update(readFileSync(join(pyRoot, relPath)))
  }
  const buildId = hash.digest("hex").slice(0, 16)

  const cacheDir = resolve(repoRoot, "node_modules/.cache/pylon-build")
  mkdirSync(cacheDir, { recursive: true })
  const generatedManifestPath = join(cacheDir, "embedded-assets.generated.ts")

  const lines: string[] = [
    `import daemonAssetPath from ${JSON.stringify(daemonPath)} with { type: "file" }`,
    ...pythonRelPaths.map(
      (relPath, idx) =>
        `import py${idx} from ${JSON.stringify(join(pyRoot, relPath))} with { type: "file" }`,
    ),
    "",
    "export const EMBEDDED_RUNTIME = {",
    `  version: ${JSON.stringify(opts.version)},`,
    `  history: ${JSON.stringify(readBuildHistory(repoRoot))},`,
    `  buildId: ${JSON.stringify(buildId)},`,
    "  daemonAssetPath,",
    "  pythonFiles: [",
    ...pythonRelPaths.map(
      (relPath, idx) => `    { relPath: ${JSON.stringify(relPath)}, assetPath: py${idx} },`,
    ),
    "  ],",
    "} as const",
    "",
  ]
  writeFileSync(generatedManifestPath, lines.join("\n"), "utf8")

  const outPath = resolve(repoRoot, opts.outfile)
  mkdirSync(dirname(outPath), { recursive: true })

  const result = await Bun.build({
    entrypoints: [resolve(repoRoot, "src/index.tsx")],
    compile: { outfile: outPath },
    minify: true,
    // Without this the bundle inlines a non-production NODE_ENV and ships React's development build.
    define: { "process.env.NODE_ENV": JSON.stringify("production") },
    plugins: [
      {
        name: "pylon-embed-runtime",
        setup(build) {
          build.onResolve({ filter: /^\.\/embedded-assets$/ }, (args) => {
            if (args.importer.endsWith("embedded-runtime.ts")) {
              return { path: generatedManifestPath }
            }
            return null
          })
        },
      },
    ],
  })

  if (!result.success) {
    for (const log of result.logs) {
      console.error(log)
    }
    process.exit(1)
  }

  const sizeMb = (statSync(outPath).size / (1024 * 1024)).toFixed(1)
  console.log(
    `Built ${outPath} (${sizeMb} MB, version=${opts.version}, buildId=${buildId}, pyFiles=${pythonRelPaths.length})`,
  )
}

await main()
