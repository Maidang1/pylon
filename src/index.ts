import { existsSync } from "node:fs"
import { homedir } from "node:os"
import { join, resolve } from "node:path"
import { handleCliArgs } from "./client/cli"
import { ensureEmbeddedRuntime, getChangelog } from "./client/embedded-runtime"

if (import.meta.main) {
  try {
    const cli = await handleCliArgs()
    if (cli !== true) {
      const home = resolve(process.env.PYLON_HOME ?? join(homedir(), ".pylon"))
      const runtime = await ensureEmbeddedRuntime(home)
      const tui = runtime?.tuiBin ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylon-tui")
      if (!runtime && !existsSync(tui)) throw new Error(`Missing ${tui}. Build it with bun run build:zig.`)
      // Replace the launcher so the TUI owns the foreground PID and terminal.
      process.execve!(tui, cli ? [tui, "--session", cli.sessionId] : [tui], {
        ...process.env,
        PYLON_CHANGELOG: getChangelog(),
        PYLON_DAEMON_BIN: runtime?.daemonBin ?? resolve(import.meta.dir, "../zig/zig-out/bin/pylond"),
        PYLON_PYTHON_SCRIPT: runtime?.pythonScript ?? resolve(import.meta.dir, "../python/ptc_worker/runtime.py"),
      })
    }
  } catch (error) {
    console.error(error instanceof Error ? error.message : String(error))
    process.exitCode = 1
  }
}
