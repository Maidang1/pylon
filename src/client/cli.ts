import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs"
import { homedir, tmpdir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { DaemonClient } from "./daemon-client"
import { ensureEmbeddedRuntime, getPylonVersion, hasEmbeddedRuntime } from "./embedded-runtime"

function printHelp(): void {
  console.log(`pylon ${getPylonVersion()}

Usage:
  pylon-agent              Launch the interactive TUI
  pylon-agent doctor       Verify embedded/local runtime, python3, and pylond startup
  pylon-agent --version    Print version
  pylon-agent --help       Print this help

Environment variables:
  PYLON_HOME       State and extracted runtime directory (default: ~/.pylon)
  PYLON_SOCK       Unix socket path for pylond (default: $PYLON_HOME/pylond.sock)
  OPENAI_API_KEY   API key for the model provider
  OPENAI_BASE_URL  OpenAI-compatible base URL
  OPENAI_MODEL     Model identifier`)
}

async function runDoctor(): Promise<number> {
  const version = getPylonVersion()
  console.log(`pylon ${version}`)

  const homeDir = process.env.PYLON_HOME ?? join(homedir(), ".pylon")
  let daemonBin: string
  let pythonScript: string

  if (hasEmbeddedRuntime()) {
    const extracted = await ensureEmbeddedRuntime(homeDir)
    if (!extracted) {
      console.error("doctor failed: embedded runtime did not materialize")
      return 1
    }
    daemonBin = extracted.daemonBin
    pythonScript = extracted.pythonScript
  } else {
    daemonBin = resolve(import.meta.dir, "../../zig/zig-out/bin/pylond")
    pythonScript = resolve(import.meta.dir, "../../python/ptc_worker/runtime.py")
  }

  console.log(`daemon: ${daemonBin}`)
  console.log(`python_script: ${pythonScript}`)

  if (!existsSync(daemonBin)) {
    console.error(`doctor failed: missing daemon binary at ${daemonBin}`)
    return 1
  }
  if (!existsSync(pythonScript)) {
    console.error(`doctor failed: missing python runtime at ${pythonScript}`)
    return 1
  }

  const pyPkgRoot = dirname(dirname(pythonScript))
  const pyCheck = Bun.spawnSync(
    [
      "python3",
      "-c",
      "import sys; sys.path.insert(0, sys.argv[1]); import ptc_worker.runtime; print(sys.version.split()[0])",
      pyPkgRoot,
    ],
    { stdout: "pipe", stderr: "pipe" },
  )
  if (pyCheck.exitCode !== 0) {
    const stderr = Buffer.from(pyCheck.stderr).toString("utf8").trim()
    console.error(`doctor failed: python3 check failed (exit ${pyCheck.exitCode})${stderr ? `: ${stderr}` : ""}`)
    return 1
  }
  const pyVersion = Buffer.from(pyCheck.stdout).toString("utf8").trim()
  console.log(`python3: ${pyVersion}`)

  const sockBase = join(tmpdir(), "pylon-doc-").length + 20 < 100 ? tmpdir() : "/tmp"
  const docTmp = mkdtempSync(join(sockBase, "pylon-doc-"))
  const socketPath = join(docTmp, "pylond.sock")
  const pidPath = `${socketPath}.pid`
  const client = new DaemonClient({
    socketPath,
    homeDir,
    workspace: docTmp,
    daemonBin,
    pythonScript,
    autoSpawn: true,
  })

  try {
    await client.connect()
    client.close()
  } catch (err) {
    client.close()
    console.error(`doctor failed: daemon check failed: ${err instanceof Error ? err.message : String(err)}`)
    return 1
  } finally {
    try {
      if (existsSync(pidPath)) {
        const pid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10)
        if (Number.isInteger(pid) && pid > 1 && pid !== process.pid) {
          try {
            process.kill(pid, "SIGTERM")
          } catch {
            // Already exited
          }
          for (let i = 0; i < 20; i++) {
            try {
              process.kill(pid, 0)
              await Bun.sleep(50)
            } catch {
              break
            }
          }
        }
      }
    } catch {
      // Ignore cleanup errors
    }
    rmSync(docTmp, { recursive: true, force: true })
  }

  console.log("status: ok")
  return 0
}

/**
 * Handles standalone CLI flags (`--version`, `--help`, `doctor`) before
 * initializing the TUI renderer. Returns `true` if a command was handled.
 */
export async function handleCliArgs(argv: string[] = process.argv.slice(2)): Promise<boolean> {
  const arg = argv[0]
  if (arg === "-v" || arg === "--version") {
    console.log(`pylon ${getPylonVersion()}`)
    return true
  }
  if (arg === "-h" || arg === "--help") {
    printHelp()
    return true
  }
  if (arg === "doctor") {
    const code = await runDoctor()
    process.exit(code)
  }
  return false
}
