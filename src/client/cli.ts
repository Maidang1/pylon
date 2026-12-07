import { FACTORY_HELP, factoryCommand } from "./factory-cli"
import { TASK_HELP, startGoal, taskCli } from "./task-cli"
import { namedWorktree } from "./workspace-tools"
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs"
import { homedir, tmpdir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { daemonLogs, daemonStatus } from "./daemon-diagnostics"
import { checkNpmRelease } from "./release-check"
import { DaemonClient } from "./daemon-client"
import { headlessCommand } from "./headless-cli"
import { handleInspectCli } from "./inspect-cli"
import { MANAGE_HELP, runManageCommand } from "./manage-cli"
import { archiveCommand, controlCommand, sessionCommand } from "./session-cli"
import { ensureEmbeddedRuntime, getPylonVersion, hasEmbeddedRuntime } from "./embedded-runtime"

function printHelp(): void {
  console.log(`pylon ${getPylonVersion()}

Usage:
  pylon-agent rpc           Bridge local pylond JSONL over stdio (rpc --help for the wire format)
  pylon-agent acp           Serve ACP v1 over stdin/stdout for local editors
  pylon-agent --daemon-socket <path> [command]   Select the local Unix socket
  pylon-agent --cwd <path> [command]    Run in a specific workspace
  pylon-agent --worktree <name> [command]   Create or reopen an isolated Git worktree
  pylon-agent              Start a new session in the interactive TUI
  pylon-agent exec|print [--session ID] [--jsonl] [PROMPT|-]
                           Run one turn. Reads stdin when PROMPT is omitted or "-".
                           -p and --print are aliases. Pending approvals are rejected.
  pylon-agent --fork ID                         Open an independent copy in the TUI
  pylon-agent session export ID [PATH] | session import PATH
  pylon-agent session fork ID [TITLE] [--turn ID] | session rename ID TITLE
  pylon-agent session list [--all] [--json]      List workspace sessions
  pylon-agent list|agents [--all] [--json]      Aliases for session list
  pylon-agent session status [ID] [--json]       Inspect a session (default: latest)
  pylon-agent trace [--no-open]                 Browse historical execution traces locally
  pylon-agent trace scan [--json]               List possible agent problems in workspace sessions
  pylon-agent resume|attach [ID]                 Open the session in the TUI
  pylon-agent -r ID | -c                        Resume by ID or continue the latest session
  pylon-agent send ID [--steer|--follow-up] MESSAGE   Submit user input (default: steer)
  pylon-agent stop ID                           Clear pending inputs and interrupt the turn
  pylon-agent prompt|skills|model list|diff|review   Inspect or review the workspace
${FACTORY_HELP}
${TASK_HELP}
${MANAGE_HELP}
  pylon-agent update       Install the latest npm release globally and restart pylond
  pylon-agent update --check  Compare the current version with npm latest
  pylon-agent daemon status [--json]   Probe the existing socket and inspect its PID file
  pylon-agent daemon logs [--lines N]  Read the local daemon log (default: last 100 lines)
  pylon-agent daemon restart  Restart pylond using this installation
  pylon-agent doctor       Verify embedded/local runtime, python3, and pylond startup
  pylon-agent --version    Print version
  pylon-agent --help       Print this help

Environment variables:
  PYLON_HOME       State and extracted runtime directory (default: ~/.pylon)
  PYLON_DAEMON_LOG  Local daemon log path (default: $PYLON_HOME/pylond.log)
  PYLON_SOCK       Unix socket path for pylond (default: $PYLON_HOME/pylond.sock)
  PYLON_TERMINAL_STATUS  Set to 1 to report TUI status to supporting terminals
  PYLON_PROVIDER   Default model protocol: responses or anthropic
  ANTHROPIC_API_KEY, ANTHROPIC_BASE_URL, ANTHROPIC_MODEL   Anthropic Messages defaults
  OPENAI_API_KEY   API key for the Responses provider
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

function runUpdate(): void {
  const prefix = Bun.spawnSync(["npm", "prefix", "-g"], { stdout: "pipe", stderr: "inherit" })
  if (prefix.exitCode !== 0) throw new Error("Could not locate the global npm prefix")
  const install = Bun.spawnSync(["npm", "install", "-g", "--include=optional", "@madinah/pylon-agent@latest"], { stdio: ["inherit", "inherit", "inherit"] })
  if (install.exitCode !== 0) throw new Error("npm install failed")
  const binary = join(prefix.stdout.toString().trim(), "bin", "pylon-agent")
  const help = Bun.spawnSync([binary, "--help"])
  if (help.exitCode !== 0 || !help.stdout.toString().includes("pylon-agent daemon restart")) {
    throw new Error("The installed npm release does not support daemon restart")
  }
  const restart = Bun.spawnSync([binary, "daemon", "restart"], { stdio: ["inherit", "inherit", "inherit"] })
  if (restart.exitCode !== 0) throw new Error("Installed the npm release, but daemon restart failed")
}

export async function handleCliArgs(argv: string[] = process.argv.slice(2)): Promise<boolean | { sessionId: string }> {
  const arg = argv[0]
  if (!arg) return false
  if (arg === "--mode" && (argv[1] === "text" || argv[1] === "json")) {
    return handleCliArgs(["exec", ...(argv[1] === "json" ? ["--jsonl"] : []), ...argv.slice(2)])
  }
  if (arg === "--daemon-socket") {
    if (!argv[1] || argv[1].startsWith("-")) throw new Error("Missing socket path")
    process.env.PYLON_SOCK = resolve(argv[1])
    return handleCliArgs(argv.slice(2))
  }
  if (arg === "--goal") return startGoal(argv.slice(1))
  if (arg === "--fork") return archiveCommand("fork", argv.slice(1), true)
  if (arg === "--cwd" || arg === "--worktree") {
    const value = argv[1]
    if (!value || value.startsWith("-")) throw new Error(`Missing argument to ${arg}`)
    if (arg === "--cwd") process.chdir(value)
    else process.chdir(await namedWorktree(process.cwd(), process.env.PYLON_HOME ?? join(homedir(), ".pylon"), value))
    return handleCliArgs(argv.slice(2))
  }
  if (arg === "-v" || arg === "--version") {
    console.log(`pylon ${getPylonVersion()}`)
    return true
  }
  if (arg === "-h" || arg === "--help") {
    printHelp()
    return true
  }
  if (arg === "update" || arg === "daemon") {
    try {
      if (arg === "update") {
        if (argv.length === 1) runUpdate()
        else if (argv.length === 2 && argv[1] === "--check") checkNpmRelease()
        else throw new Error("Usage: pylon-agent update [--check]")
      } else if (argv[1] === "status") {
        process.exitCode = await daemonStatus(argv.slice(2))
      } else if (argv[1] === "logs") {
        process.exitCode = daemonLogs(argv.slice(2))
      } else if (argv[1] === "restart" && argv.length === 2) {
        const client = new DaemonClient({ autoSpawn: false, workspace: process.cwd() })
        try {
          await client.restartDaemon()
          console.log(`pylon ${getPylonVersion()} daemon ready at ${client.socketPath}`)
        } finally {
          client.close()
        }
      } else throw new Error("Usage: pylon-agent daemon status [--json] | logs [--lines N] | restart")
      return true
    } catch (error) {
      console.error(`pylon ${argv.join(" ")} failed: ${error instanceof Error ? error.message : error}`)
      process.exit(1)
    }
  }
  if (arg === "rpc" || (arg === "--mode" && argv[1] === "rpc")) {
    const { runRpc } = await import("./rpc-cli")
    await runRpc(argv.slice(arg === "rpc" ? 1 : 2))
    return true
  }
  if (arg === "acp" || (arg === "--mode" && argv[1] === "acp")) {
    const { runAcp } = await import("./acp")
    await runAcp()
    return true
  }
  if (arg === "trace") {
    const { runTraceScan, runTraceViewer } = await import("../trace/server")
    if (argv[1] === "scan") {
      await runTraceScan(argv.slice(2))
      process.exit(0)
    }
    runTraceViewer(argv.slice(1))
    return true
  }
  if (arg === "doctor") {
    const code = await runDoctor()
    process.exit(code)
  }
  const printCommands = ["exec", "print", "-p", "--print"]
  if (printCommands.includes(arg)) {
    process.exitCode = await headlessCommand(argv.slice(1))
    return true
  }
  if (arg === "factory") {
    process.exitCode = await factoryCommand(argv.slice(1))
    return true
  }
  if (arg === "mcp" || arg === "package") {
    process.exitCode = await runManageCommand(argv)
    return true
  }
  if (arg === "session" || arg === "sessions") {
    const command = argv[1] ?? "list"
    if (arg === "sessions" && command.startsWith("-")) return sessionCommand("list", argv.slice(1))
    if (["export", "import", "fork", "rename"].includes(command)) return archiveCommand(command, argv.slice(2))
    if (!["list", "status", "resume", "attach"].includes(command)) throw new Error(`Unknown session command: ${command}`)
    return sessionCommand(command, argv.slice(2))
  }
  if (arg === "send" || arg === "stop") return controlCommand(arg, argv.slice(1))
  if (arg === "list" || arg === "agents") return sessionCommand("list", argv.slice(1))
  if (arg === "resume" || arg === "attach" || arg === "status") return sessionCommand(arg, argv.slice(1))
  if (["-r", "--resume", "-c", "--continue"].includes(arg)) {
    const byId = (arg === "-r" || arg === "--resume") && argv[1] && !argv[1].startsWith("-")
    const id = byId ? argv[1]! : "latest"
    const rest = argv.slice(byId ? 2 : 1)
    if (rest[0] && printCommands.includes(rest[0])) {
      process.exitCode = await headlessCommand(["--session", id, ...rest.slice(1)])
      return true
    }
    if (rest.length) throw new Error(`Unexpected arguments to ${arg}`)
    return sessionCommand("resume", [id])
  }
  if (arg === "goal" || arg === "schedule") {
    await taskCli(argv)
    return true
  }
  if (await handleInspectCli(argv)) return true
  throw new Error(`Unknown command: ${arg}. See pylon-agent --help.`)
}
