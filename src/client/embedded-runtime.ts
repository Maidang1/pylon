import { chmodSync, existsSync, mkdirSync, mkdtempSync, renameSync, rmSync } from "node:fs"
import { dirname, join } from "node:path"
import { readBuildHistory } from "./build-history"
import { EMBEDDED_RUNTIME } from "./embedded-assets"

export interface RuntimePaths {
  runtimeDir: string
  daemonBin: string
  tuiBin: string
  pythonScript: string
}

export function hasEmbeddedRuntime(): boolean {
  return EMBEDDED_RUNTIME !== null
}

export function getPylonVersion(): string {
  return EMBEDDED_RUNTIME?.version ?? "dev"
}

export function getChangelog(): string {
  const history = EMBEDDED_RUNTIME?.history ?? readBuildHistory(join(import.meta.dir, "../.."))
  return history ? `Pylon ${getPylonVersion()} · recent commits\n${history}` : "This build has no recorded commit history."
}

export function getEmbeddedRuntimePaths(homeDir: string): RuntimePaths | null {
  if (!EMBEDDED_RUNTIME) return null
  const runtimeDir = join(homeDir, "runtime", EMBEDDED_RUNTIME.buildId)
  return {
    runtimeDir,
    daemonBin: join(runtimeDir, "pylond"),
    tuiBin: join(runtimeDir, "pylon-tui"),
    pythonScript: join(runtimeDir, "python", "ptc_worker", "runtime.py"),
  }
}

/**
 * Extracts embedded `pylon-tui`, `pylond`, and `python/ptc_worker/**` assets into
 * `<homeDir>/runtime/<buildId>/` atomically on first use for this build ID.
 */
export async function ensureEmbeddedRuntime(
  homeDir: string,
): Promise<RuntimePaths | null> {
  const bundle = EMBEDDED_RUNTIME
  if (!bundle) return null

  const paths = getEmbeddedRuntimePaths(homeDir)
  if (!paths) return null

  const readyMarker = join(paths.runtimeDir, ".ready")
  const isReady = () => [readyMarker, paths.tuiBin, paths.daemonBin, paths.pythonScript].every(path => existsSync(path))
  if (isReady()) return paths

  const runtimeParent = join(homeDir, "runtime")
  mkdirSync(runtimeParent, { recursive: true })
  const tmpDir = mkdtempSync(join(runtimeParent, `.tmp-${bundle.buildId}-`))

  try {
    const tmpDaemon = join(tmpDir, "pylond")
    await Bun.write(tmpDaemon, Bun.file(bundle.daemonAssetPath))
    chmodSync(tmpDaemon, 0o755)

    const tmpTui = join(tmpDir, "pylon-tui")
    await Bun.write(tmpTui, Bun.file(bundle.tuiAssetPath))
    chmodSync(tmpTui, 0o755)

    for (const file of bundle.pythonFiles) {
      const dest = join(tmpDir, "python", "ptc_worker", file.relPath)
      mkdirSync(dirname(dest), { recursive: true })
      await Bun.write(dest, Bun.file(file.assetPath))
    }

    await Bun.write(join(tmpDir, ".ready"), `${bundle.buildId}\n`)

    try {
      renameSync(tmpDir, paths.runtimeDir)
    } catch (err) {
      if (isReady()) {
        rmSync(tmpDir, { recursive: true, force: true })
      } else {
        throw err
      }
    }
  } catch (err) {
    rmSync(tmpDir, { recursive: true, force: true })
    throw err
  }

  return paths
}
