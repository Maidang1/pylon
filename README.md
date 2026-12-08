# pylon

## System Overview

Pylon is a local single-user PTC-first coding agent structured as a three-tier runtime alongside build/release tooling and a static documentation site:

- **Interactive terminal client (`pylon-tui`)** uses Zig 0.17.1 and the official OpenTUI native module. It opens the terminal and connects to `pylond` over Unix-socket NDJSON. [Client entry point](zig/tui/main.zig)
- **Native Zig CLI (`zig/cli/`)** handles headless, ACP, RPC and the trace viewer. Interactive launches hand the foreground terminal to `pylon-tui`. [Launcher](zig/cli_main.zig)
- **Zig Daemon (`zig/`)**: Single-owner local daemon (`[zig/main.zig:main]`, `[zig/daemon/server.zig:DaemonServer]`, `[zig/runtime.zig:Runtime]`) orchestrating agent turns (`[zig/agent/loop.zig:runTurnThread]`), permission policies (`[zig/policy/policy.zig:Policy]`), OS sandboxing (`[zig/sandbox/sandbox.zig:wrap]`), streaming LLM clients (`[zig/llm/responses.zig:stream]`), MCP registries (`[zig/mcp/registry.zig:McpRegistry]`), branching/rewindable sessions (`[zig/session/session.zig:Session]`, `[zig/session/shadow_git.zig:ShadowGit]`), RLM subagent scheduling (`[zig/rlm/scheduler.zig:RlmScheduler]`), and the Python PTC stdio bridge (`[zig/ptc/bridge.zig:PtcBridge]`).
- **Python 3.12 PTC Execution Kernel (`python/`)**: Persistent async REPL worker (`[python/ptc_worker/runtime.py:PtcRuntime]`), NDJSON stdio RPC transport (`[python/ptc_worker/rpc.py:RpcTransport]`), dill-backed namespace snapshotting (`[python/ptc_worker/state.py:snapshot_namespace]`), and host-bridged SDKs (`python/ptc_worker/sdk/`) including workspace/shell/MCP/RLM/Factory APIs.

## Subdirectories & System Boundaries

- **Terminal UI** includes the prompt editor, timeline, approval and configuration panels, and socket transport. [Zig client sources](zig/tui/)
- **CLI and diagnostics** include the noninteractive commands and HTTP trace viewer. These run natively in Zig, without Bun. TypeScript is limited to development tooling/tests and the separate site. [CLI](zig/cli/README.md) · [Trace viewer](zig/cli/trace.zig)
- **Zig Daemon (`pylond`)**: [`./zig/README.md`](./zig/README.md) — Daemon binary entrypoint (`[zig/main.zig:main]`), process-wide `Runtime` (`[zig/runtime.zig:Runtime]`), Unix socket RPC server (`[./zig/daemon/README.md](./zig/daemon/README.md)`), agent loop (`[./zig/agent/README.md](./zig/agent/README.md)`), harness/skills (`[./zig/harness/README.md](./zig/harness/README.md)`), LLM clients (`[./zig/llm/README.md](./zig/llm/README.md)`), MCP (`[./zig/mcp/README.md](./zig/mcp/README.md)`), policy/protocol/sandbox (`[./zig/policy/README.md](./zig/policy/README.md)`, `[./zig/protocol/README.md](./zig/protocol/README.md)`, `[./zig/sandbox/README.md](./zig/sandbox/README.md)`), PTC bridge (`[./zig/ptc/README.md](./zig/ptc/README.md)`), RLM (`[./zig/rlm/README.md](./zig/rlm/README.md)`), sessions (`[./zig/session/README.md](./zig/session/README.md)`), and concurrency utilities (`[./zig/util/README.md](./zig/util/README.md)`).
- **Python PTC Worker & SDKs**: [`./python/README.md`](./python/README.md) — Intermediate blueprint for the Python 3.12 async REPL worker (`[./python/ptc_worker/README.md](./python/ptc_worker/README.md)`) and host-bridged SDK modules (`[./python/ptc_worker/sdk/README.md](./python/ptc_worker/sdk/README.md)`).
- **Build, Hot-Reload & npm Packaging**: [`./scripts/README.md`](./scripts/README.md) — Release binary compiler embedding `pylon-tui`, `pylond` and `python/ptc_worker` (`[scripts/build-release.ts:main]`), live-reload dev script (`[scripts/hot-reload.sh:--watch]`), and npm tarball/publish scripts (`[./scripts/npm/README.md](./scripts/npm/README.md)`).
- **Documentation & Research Site**: [`./site/README.md`](./site/README.md) — Static Vite + React + TypeScript site (`[site/vite.config.ts:default]`, `[site/src/App.tsx:App]`) covering features, architecture diagrams, workflows, blog posts, research notes, and podcast transcripts.

## Global Invariants

- **Single-Daemon Home Ownership**: `pylond` enforces exclusive ownership of `$PYLON_HOME` via `flock(LOCK_EX | LOCK_NB)` on `<home_dir>/pylond.lock` (`[zig/main.zig:lockHome]`) and probes `UnixAddress.connect` before binding (`[zig/daemon/server.zig:DaemonServer.listenAndServe]`). Clients verify `pylond` via `ps` before restarting stale daemons (`[zig/client_paths.zig:Paths.stopStale]`).
- **Session ID & Path Safety**: Wire protocol session IDs are restricted to 1..=64 bytes of `[A-Za-z0-9_-]` (`[zig/protocol/frames.zig:isValidSessionId]`); workspace paths are canonicalized to block symlink escapes and `.git` writes (`[zig/policy/policy.zig:resolvePath]`); and `python_repl`-only tool calls plus sandbox wrapping (`bwrap` / `sandbox-exec`) gate execution (`[zig/agent/loop.zig:modelLoop]`, `[zig/sandbox/sandbox.zig:wrap]`).
- **Ordered Persistence & Bounded IPC**: Session `seq` assignment, JSONL journal appends, and event replay are serialized under `Session.file_mutex` (`[zig/session/session.zig:Session.file_mutex]`); outbound daemon socket queues cap at 64 MiB (`[zig/daemon/server.zig:MAX_QUEUE_BYTES]`); Python REPL protocol streams isolate fds 0/1 from user stdout (`[python/ptc_worker/runtime.py:_isolate_protocol_fds]`); and root-only `dill` snapshots (`PYLONKS1`) enforce size caps (`[python/ptc_worker/state.py:snapshot_namespace]`, `[zig/ptc/bridge.zig:PtcBridge]`).
- **Embedded Build Integrity**: Standalone release executables embed `pylon-tui`, `pylond`, and the Python worker files. Their contents contribute to a 16-character `buildId` (`[scripts/build-release.ts:main]`) used to name extracted runtime directories; clients check `.ready` and required entrypoints before reusing them (not a content rehash) (`[zig/cli/embedded.zig:extract]`).

## Global Side Effects

- **Local Filesystem & `$PYLON_HOME`**: `pylond` and client tools create/update `<home_dir>/pylond.lock`, Unix socket `$PYLON_SOCK`, PID/log files, `config.json`, `sessions/index.json`, branch JSONL journals, bare shadow Git repos (`<home_dir>/shadow/<hash>.git`), `kernel-state.{dill,json}`, and `long-tasks.json` (`[zig/main.zig:main]`, `[zig/session/store.zig:SessionStore]`, `[zig/session/shadow_git.zig:ShadowGit.git]`, `[zig/agent/long_tasks.zig:save]`, `[zig/cli/embedded.zig:extract]`).
- **Subprocess & Network Boundaries**: `pylond` spawns `python3` PTC workers, `git`, `rg`, `curl` (for `/models`), shell process groups, and stdio/HTTP MCP servers, and performs streaming HTTPS requests to OpenAI Responses or Anthropic Messages APIs (`[zig/ptc/bridge.zig:ensureStarted]`, `[zig/ptc/shell.zig:run]`, `[zig/llm/responses.zig:stream]`, `[zig/llm/models.zig:list]`, `[zig/mcp/stdio.zig:StdioTransport.spawn]`, `[zig/mcp/http.zig:HttpTransport.post]`).

## System Verification

- Run full workspace checks: `bun run build:zig && bun run test:zig && bun run test:py && bun test && bun run typecheck`
- Run documentation site build: `cd site && npm run build`

## Install

```bash
npm install -g @madinah/pylon-agent
pylon-agent doctor
pylon-agent
```

Run `pylon-agent update` to install the latest global npm release and restart the daemon. Finish active tasks and close open TUI clients before updating. The command respects `PYLON_HOME` and `PYLON_SOCK`.

For a one-off run, use `npx @madinah/pylon-agent`. npm installs the binary for your architecture on macOS or glibc-based Linux, with arm64 and x64 builds available. Keep Python 3.12 (`python3`) on `PATH` for the embedded PTC kernel. Installed commands do not require Bun; npm uses a small Node wrapper to select the native binary.

## Terminal theme

Pylon starts in `dark` by default. Run `/theme light` or `/theme dark` in the TUI to change the appearance immediately, or `/theme` to see the current theme. To choose a theme at startup, run `PYLON_THEME=light pylon-agent` or export `PYLON_THEME` in your shell. Changes made with `/theme` apply until you close the TUI.

## Use Anthropic Messages

Pylon defaults to Responses. To start a daemon with Anthropic Messages, set these variables in the shell that starts it. Replace the example value with your API key.

```bash
export PYLON_PROVIDER=anthropic
export ANTHROPIC_API_KEY='<your-api-key>'
pylon-agent
```

| Optional variable | Pylon default | What it selects |
| --- | --- | --- |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com/v1` | Versioned API base. Pylon appends `/messages` or `/models`. |
| `ANTHROPIC_MODEL` | `claude-sonnet-4-6` | Model ID for Messages requests. |

A saved `provider` in `$PYLON_HOME/config.json` (normally `~/.pylon/config.json`) takes precedence over `PYLON_PROVIDER`. Older files containing `base_url`, `model`, or `api_key` without a provider select Responses. To switch an existing daemon, use `/config` to select Anthropic and enter its key, then `/models` to choose a model. Model discovery reuses credentials only for the same provider and base URL.

For Anthropic, `/effort default` leaves thinking up to the model and `/effort none` disables it. The levels `low`, `medium`, `high`, `xhigh`, and `max` request adaptive thinking with the selected effort. Support varies by model. `/tier auto` uses the API default and `/tier default` requests `standard_only`.

## Local workflows

| Task | Entry point |
| --- | --- |
| Run one turn from a script | `pylon-agent exec --jsonl "summarize the staged changes"` |
| Inspect execution history in a local browser | `pylon-agent trace` (use `--no-open` to print the URL only) |
| List likely agent mistakes across sessions | `pylon-agent trace scan` (add `--json` for scripts) |
| Reopen a conversation | `pylon-agent session list`, then `pylon-agent resume ID` |
| Continue in an isolated checkout | `pylon-agent --worktree review` |
| Review the current diff | `/review` in the TUI, or `pylon-agent review` |
| Investigate another line of thought | `/tree` lists turns, `/fork --turn ID` starts before a turn, and `/tree ID` continues after it |
| Keep working until a check passes | `/goal --turns 4 Fix the failing tests --gate bun test` |
| Poll a build immediately and then every 5 minutes | `/loop 5m Check the build` or `/loop Check the build every 5 minutes` |
| Run a prompt on weekdays at 09:30 UTC | `/schedule cron 30 9 * * MON-FRI Summarize pending changes` |
| Connect an ACP editor | Configure the local agent command as `pylon-agent acp` |

In the trace viewer, select a session and branch, then select a step to see the original instruction, recorded output, and the agent’s next action. Use the timeline buttons to jump to a failure, timeout, or later user message. The viewer reads persisted root sessions in the current workspace.

The Possible problems list flags steps worth checking first: failed turns, errors, calls that never ran (rejected, malformed or unknown), cells that finished OK although an SDK call inside failed, the same failure three times in a turn, identical code retried after it failed, an answer given right after a failure, truncated output that was never read, kernel crashes, and user rewinds, interruptions or mid-turn corrections. A Python step lists the SDK calls it made (`sh.run`, `edit`, `fs`, `rlm` and others) with their exit codes; output is not recorded. Sessions recorded before these events existed show fewer problems.

Select a compaction to compare the size and makeup of the model history with the summary that replaced it. Follow the links to earlier user messages or the first agent action under that summary. New records include the trigger, any requested focus, and token usage when the provider reports it. For older sessions the viewer reconstructs history sizes from journal entries. Branch token totals count recorded model usage along the selected branch. History size is measured in bytes and excludes inline image data.

With `/loop Check the build`, the model checks now and chooses a delay of 1–60 minutes or stops when the work is done. Fixed intervals accept seconds, minutes, hours, and days (`s`, `m`, `h`, `d`) and start counting again after each run finishes. A busy session runs the check when it next becomes idle.

A bare `/loop` or `/loop 15m` uses the first available instructions from `.pylon/loop.md`, `.claude/loop.md`, or `$PYLON_HOME/loop.md` (default `~/.pylon/loop.md`). Each iteration rereads the file. With no file, Pylon checks unfinished work, pending reviews, and failing checks. Loops belong to the local daemon session and can continue after the TUI detaches. They expire after 30 days. Use `/schedule list` to see the job ID and next run, `/schedule pause ID` to pause, or `/schedule remove ID` to cancel.

The feature comparison is under **技术调研分析 → Prime Agent 与 Pylon 功能对照** in the project site at `#research/agent-parity`. It links the upstream sources and explains the implementation status and trade-offs. See [workspace instructions and skills](docs/workspace-customization.md) and [local Factory machines](docs/local-factory.md) for runnable examples.

## Develop

Install Zig 0.17.1 and Bun 1.3.14 or later. The first build downloads the pinned OpenTUI source archive. For an offline build, set `PYLON_OPENTUI_ARCHIVE` to a local copy. [Dependency preparation](scripts/prepare-opentui.sh)

To install dependencies:

```bash
bun install
```

To run:

```bash
bun dev
```

Build the CLI, terminal client and daemon, then run the tests with

```bash
bun run build:zig
bun run test:zig   # Zig unit tests
bun run test:py    # Python kernel tests
bun test           # end-to-end (mock Responses API) + UI tests
```

Architecture: see [docs/DESIGN.md](docs/DESIGN.md) and the interactive diagram [docs/architecture.html](docs/architecture.html).

To typecheck:

```bash
bun run typecheck
```

## Release

Pushing a version tag such as `v0.0.2` runs **Release npm**. The workflow builds and tests all four binaries, packs them into npm tarballs, and publishes the platform packages before the CLI. Stable versions use `latest` and prereleases use `next`. To build tarballs without publishing, run the workflow from `main` with the version and `mode=pack`.

Publish the first npm version from a terminal logged in as a member with publish access to `@madinah`. Use the run ID of a successful **Release npm** build in `pack` mode:

```bash
npm login --registry https://registry.npmjs.org
./scripts/npm/publish.sh 0.0.1 --run <run-id>
```

If you already downloaded the `npm-tarballs` artifact, pass the extracted directory instead of `--run <run-id>`. npm prompts for 2FA during publishing as required. If the upload stops partway through, rerun the script with the same tarballs to resume.

In npm package settings, add a GitHub Actions [Trusted Publisher](https://docs.npmjs.com/trusted-publishers/) to `@madinah/pylon-agent` and each of its four platform packages (`-darwin-arm64`, `-darwin-x64`, `-linux-arm64`, `-linux-x64`). Use GitHub owner `Maidang1`, repository `pylon`, and workflow filename `release.yml`. Leave the environment name blank and enable **Allow npm publish**. For subsequent releases, push the version tag or manually dispatch with `mode=publish` from `main`.

To resume a partial publish in CI, use `mode=publish` and set `artifact_run` to the run ID that built the original tarballs. This reuses the exact files whose checksums npm records.

To build a standalone binary locally into `dist/pylon-agent`:

```bash
bun run build
```

This project was created using `bun create tui`. [create-tui](https://github.com/msmps/create-tui) is the easiest way to get started with OpenTUI.
