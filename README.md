# pylon

## System Overview

Pylon is a local single-user PTC-first coding agent structured as a three-tier runtime alongside build/release tooling and a static documentation site:

- **Interactive terminal client (`pylon-tui`)** uses Zig 0.17.1 and the official OpenTUI native module. It opens the terminal and connects to `pylond` over Unix-socket NDJSON. [Client entry point](zig/clients/tui/main.zig)
- **Native Zig CLI (`zig/clients/cli/`)** handles headless, ACP, RPC and the trace viewer. Interactive launches hand the foreground terminal to `pylon-tui`. [Launcher](zig/clients/cli/main.zig)
- **Zig Daemon (`zig/`)**: A supervisor (`[zig/daemon/supervisor.zig:Supervisor]`) owns the socket and routes each client to a worker process; every root session a client opens runs in its own worker. Workers host the engine (`[zig/main.zig:main]`, `[zig/daemon/server.zig:DaemonServer]`, `[zig/engine/runtime.zig:Runtime]`) orchestrating agent turns (`[zig/engine/agent/loop.zig:runTurnThread]`), permission policies (`[zig/engine/policy/policy.zig:Policy]`), OS sandboxing (`[zig/engine/policy/sandbox/sandbox.zig:wrap]`), streaming LLM clients (`[zig/engine/llm/responses.zig:stream]`), MCP registries (`[zig/engine/mcp/registry.zig:McpRegistry]`), branching/rewindable sessions (`[zig/engine/session/session.zig:Session]`, `[zig/engine/session/shadow_git.zig:ShadowGit]`), RLM subagent scheduling (`[zig/engine/agent/rlm/scheduler.zig:RlmScheduler]`), and the Python PTC stdio bridge (`[zig/engine/kernel/bridge.zig:PtcBridge]`).
- **Python 3.12 PTC Execution Kernel (`python/`)**: Persistent async REPL worker (`[python/ptc_worker/runtime.py:PtcRuntime]`), NDJSON stdio RPC transport (`[python/ptc_worker/rpc.py:RpcTransport]`), dill-backed namespace snapshotting (`[python/ptc_worker/state.py:snapshot_namespace]`), and host-bridged SDKs (`python/ptc_worker/sdk/`) including workspace/shell/MCP/RLM/Factory APIs.

The [architecture design and implementation record](docs/architecture-evolution.md) maps the four native layers and documents protocol compatibility, token refresh, session state and trace spans.

## Subdirectories & System Boundaries

- **Terminal UI** includes the prompt editor, timeline, approval and configuration panels, and socket transport. [Zig client sources](zig/clients/tui)
- **CLI and diagnostics** include the noninteractive commands and HTTP trace viewer. These run natively in Zig, without Bun. TypeScript is limited to development tooling/tests and the separate site. [CLI](zig/clients/cli/README.md) · [Trace viewer](zig/clients/trace/trace.zig)
- **Zig Daemon (`pylond`)**: [`./zig/README.md`](./zig/README.md) — Daemon binary entrypoint (`[zig/main.zig:main]`), process-wide `Runtime` (`[zig/engine/runtime.zig:Runtime]`), Unix socket RPC server (`[./zig/daemon/README.md](./zig/daemon/README.md)`), agent loop (`[./zig/engine/agent/README.md](zig/engine/agent/README.md)`), harness/skills (`[./zig/engine/extensibility/harness/README.md](zig/engine/extensibility/harness/README.md)`), LLM clients (`[./zig/engine/llm/README.md](zig/engine/llm/README.md)`), MCP (`[./zig/engine/mcp/README.md](zig/engine/mcp/README.md)`), policy/protocol/sandbox (`[./zig/engine/policy/README.md](zig/engine/policy/README.md)`, `[./zig/core/protocol/README.md](zig/core/protocol/README.md)`, `[./zig/engine/policy/sandbox/README.md](zig/engine/policy/sandbox/README.md)`), PTC bridge (`[./zig/engine/kernel/README.md](zig/engine/kernel/README.md)`), RLM (`[./zig/engine/agent/rlm/README.md](zig/engine/agent/rlm/README.md)`), sessions (`[./zig/engine/session/README.md](zig/engine/session/README.md)`), and concurrency utilities (`[./zig/core/README.md](zig/core/README.md)`).
- **Python PTC Worker & SDKs**: [`./python/README.md`](./python/README.md) — Intermediate blueprint for the Python 3.12 async REPL worker (`[./python/ptc_worker/README.md](./python/ptc_worker/README.md)`) and host-bridged SDK modules (`[./python/ptc_worker/sdk/README.md](./python/ptc_worker/sdk/README.md)`).
- **Build, Hot-Reload & npm Packaging**: [`./scripts/README.md`](./scripts/README.md) — Release binary compiler embedding `pylon-tui`, `pylond` and `python/ptc_worker` (`[scripts/build-release.ts:main]`), live-reload dev script (`[scripts/hot-reload.sh:--watch]`), and npm tarball/publish scripts (`[./scripts/npm/README.md](./scripts/npm/README.md)`).
- **Documentation & Research Site**: [`./site/README.md`](./site/README.md) — Static Vite + React + TypeScript site (`[site/vite.config.ts:default]`, `[site/src/App.tsx:App]`) covering features, architecture diagrams, workflows, blog posts, research notes, and podcast transcripts.

## Global Invariants

- **Single-Daemon Home Ownership**: `pylond` enforces exclusive ownership of `$PYLON_HOME` via `flock(LOCK_EX | LOCK_NB)` on `<home_dir>/pylond.lock` (`[zig/daemon/main.zig:lockHome]`) and probes `UnixAddress.connect` before binding (`[zig/daemon/server.zig:listenSocket]`). Clients verify `pylond` via `ps` before restarting stale daemons (`[zig/clients/shared/paths.zig:Paths.stopStale]`).
- **One Writer per Root Session**: The supervisor records which worker writes each root session tree; workers claim a root before loading it (`[zig/engine/session/manager.zig:SessionManager.get]`, `[zig/daemon/worker_link.zig:WorkerLink.claim]`). `sessions/index.json` and `config.json` are rewritten under file locks. A crashed worker's roots restart with backoff and attached clients reopen them; workers exit when the supervisor goes away. See [docs/worker-process-design.md](docs/worker-process-design.md).
- **Session ID & Path Safety**: Wire protocol session IDs are restricted to 1..=64 bytes of `[A-Za-z0-9_-]` (`[zig/core/protocol/frames.zig:isValidSessionId]`); workspace paths are canonicalized to block symlink escapes and `.git` writes (`[zig/engine/policy/policy.zig:resolvePath]`); and `python_repl`-only tool calls plus sandbox wrapping (`bwrap` / `sandbox-exec`) gate execution (`[zig/engine/agent/loop.zig:modelLoop]`, `[zig/engine/policy/sandbox/sandbox.zig:wrap]`).
- **Ordered Persistence & Bounded IPC**: Session `seq` assignment, JSONL journal appends, and event replay are serialized under `EventLog.mutex` (`[zig/engine/session/event_log.zig:EventLog.mutex]`); outbound daemon socket queues cap at 64 MiB (`[zig/daemon/server.zig:MAX_QUEUE_BYTES]`); Python REPL protocol streams isolate fds 0/1 from user stdout (`[python/ptc_worker/runtime.py:_isolate_protocol_fds]`); and root-only `dill` snapshots (`PYLONKS1`) enforce size caps (`[python/ptc_worker/state.py:snapshot_namespace]`, `[zig/engine/kernel/bridge.zig:PtcBridge]`).
- **Embedded Build Integrity**: Standalone release executables embed `pylon-tui`, `pylond`, and the Python worker files. Their contents contribute to a 16-character `buildId` (`[scripts/build-release.ts:main]`) used to name extracted runtime directories; clients check `.ready` and required entrypoints before reusing them (not a content rehash) (`[zig/clients/cli/embedded.zig:extract]`).

## Global Side Effects

- **Local Filesystem & `$PYLON_HOME`**: `pylond` and client tools create/update `<home_dir>/pylond.lock`, Unix socket `$PYLON_SOCK`, PID/log files, `config.json`, `sessions/index.json`, branch JSONL journals, bare shadow Git repos (`<home_dir>/shadow/<hash>.git`), `kernel-state.{dill,json}`, and `long-tasks.json` (`[zig/main.zig:main]`, `[zig/engine/session/store.zig:SessionStore]`, `[zig/engine/session/shadow_git.zig:ShadowGit.git]`, `[zig/engine/agent/long_tasks.zig:save]`, `[zig/clients/cli/embedded.zig:extract]`).
- **Subprocess & Network Boundaries**: `pylond` spawns `python3` PTC workers, `git`, `rg`, `curl` (for `/models`), shell process groups, and stdio/HTTP MCP servers, and performs streaming HTTPS requests to OpenAI Responses, Chat Completions, Anthropic Messages, Google Gemini and Amazon Bedrock APIs (`[zig/engine/kernel/bridge.zig:ensureStarted]`, `[zig/core/process.zig:run]`, `[zig/engine/llm/responses.zig:stream]`, `[zig/engine/llm/models.zig:list]`, `[zig/engine/mcp/stdio.zig:StdioTransport.spawn]`, `[zig/engine/mcp/http.zig:HttpTransport.post]`).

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

## Terminal status (OSC 7501)

Pylon speaks the OSC 7501 Program Status Protocol, so terminal runtimes such as [herdr-core](https://github.com/herdrdev/herdr-core) (`hc`) can detect it without reading the screen. When the terminal answers the startup support query, the TUI reports `idle`, `working`, `done`, `error`, and `blocked` (with `kind=permission` for approval or trust prompts and `kind=question` for questions), identified as `app=pylon`. Terminals that do not answer the query receive no reports.

## Select a model provider

Pylon defaults to OpenAI Responses. Use `/provider` in the terminal or pass a provider to the launcher. See [Chat Completions](docs/chat-completions.md), [Mistral](docs/mistral.md), [Codex HTTP](docs/codex-responses.md), [Gemini and native video](docs/gemini.md), [Bedrock](docs/bedrock.md), [Azure and Vertex](docs/azure-vertex.md), [model routing](docs/model-routing.md), [saved credentials](docs/provider-login.md) and [quota recovery](docs/quota-recovery.md).

```sh
pylon-agent --provider chat_completions --model gpt-4o-mini
pylon-agent --provider google --model gemini-2.5-flash
```

While Pylon is working, press Enter to steer the current task or Alt+Enter to queue the next one. Use Alt+↑ to [edit pending messages](docs/queued-messages.md). Ctrl+S [stashes a draft](docs/prompt-editor.md).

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

See the [harness guide](docs/harness-workflows.md) for model recovery, context budgets, visual tools, delegation and cross-session learning. The [evaluation runner](evals/README.md) compares Pylon and Codex on the same disposable fixtures.

| Task | Entry point |
| --- | --- |
| Run one turn from a script | `pylon-agent exec --jsonl "summarize the staged changes"` |
| Start a named conversation with a first message | `/new --name "Parser audit" -- Check empty inputs` |
| Inspect usage and output rates | [`/context`](docs/usage-costs.md) for cache, costs and session tree totals, `/speed on` for current and average rates |
| See the exact system prompt and layer sizes | [`pylon-agent prompt --model ID --json`](docs/launch-options.md) |
| Find a conversation or reply without switching | [`/sessions`](docs/session-browser.md) with Ctrl+G to search messages, Ctrl+W to watch, Space to reply |
| Review a branch or tag a message | [`/tree`](docs/tree-browser.md) with Shift+L to label and Ctrl+L to filter |
| Save an unfinished prompt | [Ctrl+S to stash or restore, Ctrl+G to edit externally](docs/prompt-editor.md) |
| Change pending text or images | [Alt+↑ to edit, Alt+Enter to queue, `/queue --clear` to withdraw](docs/queued-messages.md) |
| Switch among available models | [Ctrl+L to open the picker, Alt+M to cycle](docs/model-picker.md) |
| Change terminal settings | [`/hotkeys` and `/reload`](docs/terminal-bindings.md), [`/attach-image` and `/attach-video`](docs/media-attachments.md) |
| Configure provider authentication | [`/login`, `login ID --device` and `auth status`](docs/provider-login.md) |
| Inspect logs and control data sharing | `/logs` and [`/telemetry` or `/traces`](docs/telemetry.md) |
| Check services or software releases | [`pylon-agent status` and `incident`](docs/host-management.md), [`/update` and `/nightly`](docs/updates.md) |
| Inspect local findings and timings without leaving the terminal | `/traces preview` opens the active branch, `r` refreshes it |
| Encourage parallel reviews in a new session | `pylon-agent --subagent-effort high` · [Delegation levels](docs/subagent-effort.md) |
| Set the maximum delegation depth for this session and future roots | `/rlm-max-depth 3 --global` |
| Check working notes, claims and votes across a session tree | `/board [topic]` or `pylon-agent session board latest --json` · [Board and messaging](docs/prime-agent-parity.md) |
| Review a list of files with one worker per item | `pylon-agent factory run PATH` with [Factory foreach](docs/local-factory.md) |
| Find or install a machine | [`pylon-agent factory list --json` and `factory import PATH`](docs/factory-library.md) |
| Follow a background run | [`/factory runs` or `pylon-agent factory watch RUN_ID`](docs/factory-runs.md) |
| Share findings or create a new root | [Agent messages](docs/agent-messaging.md) and [session controls](docs/session-controls.md) |
| Execute independent checks in order | [`pylon-agent exec --autonomous --autonomous-gate "bun test" "Fix the parser"`](docs/autonomous.md) |
| Require a check before accepting the answer | `pylon-agent exec --gate "bun test" "Fix the parser"` or `/verify Fix the parser --gate bun test` |
| Inspect private project and personal memory settings | `pylon-agent memory status` |
| Find repeated workflows and preview proposed skills | `pylon-agent trace improve` |
| Inspect execution history in a local browser | `pylon-agent trace` (use `--no-open` to print the URL only) |
| List likely agent mistakes across sessions | `pylon-agent trace scan` (add `--json` for scripts) |
| Reopen a conversation | [`pylon-agent agents`, `--resume FILE` or `/resume ID`](docs/session-import.md) |
| Continue in an isolated checkout | `pylon-agent --worktree review` |
| Review uncommitted changes, a branch, or a single commit | `/review`, `/review --base main`, or `pylon-agent review --commit HEAD --json` |
| Implement an approved plan | `/plan Fix the filter`, then `/plan implement` to open a fresh session with the completed plan |
| Get structured output in CI | `pylon-agent exec --output-schema result.schema.json -o result.json "Check the release"` |
| Run once without saving conversation history | `pylon-agent exec --ephemeral "Summarize the staged changes"` |
| Search current documentation | `/search <question>` for one turn, `pylon-agent --search` for interactive text prompts, or `pylon-agent exec --search <question>` |
| Sign in to an HTTP MCP server | `pylon-agent mcp login NAME`, then reconnect the server with **R** in `/mcp`; `pylon-agent mcp logout NAME` removes the local grant |
| Archive or restore a conversation | `/archive`, `/sessions archived`, `/unarchive ID` or `pylon-agent session archive ID` and `pylon-agent session unarchive ID` |
| Investigate another line of thought | [`/tree`](docs/branch-switching.md) switches in place with Enter, edits with e and copies with c |
| Browse plugins and connect services | [`/plugins` and `/config resources`](docs/packages.md), [MCP discovery](docs/mcp-discovery.md) |
| Run HTTP tasks | [`pylon-agent --mode a2a`](docs/a2a.md) |
| Keep working until a check passes | `/goal --turns 4 Fix the failing tests --gate bun test` |
| Poll a build immediately and then every 5 minutes | `/loop 5m Check the build` or `/loop Check the build every 5 minutes` |
| Send a recurring reminder, starting in 10 minutes | `/heartbeat 10m Check CI` steers an active model turn. Use `/heartbeat --follow-up 10m Check CI` to [wait until idle](docs/heartbeat.md). |
| Pause, resume or stop a heartbeat in another session | Open `/heartbeats`, select a row and press `p` to toggle or `s` then `y` to stop |
| Run a prompt on weekdays at 09:30 UTC | `/schedule cron 30 9 * * MON-FRI Summarize pending changes` |
| Connect an ACP editor | Configure the local agent command as `pylon-agent acp` |

Branch review compares the merge base to HEAD. Commit review compares a commit to its first parent (including merge commits), or the empty tree for a root commit. The reviewer can search the selected source tree read-only. JSON results include a summary and findings with priority, path, line and message.

Headless runs send the schema to the selected endpoint using its native structured-output format. The endpoint must support the requested schema. JSONL streams the events. `-o` writes only the final answer after successful completion. Ephemeral runs use the same user configuration and an isolated daemon with in-memory conversation history. Tool-created workspace files still belong to the workspace.

Web search uses the provider's hosted search tool. Queries and source links appear in the timeline, in JSONL, or on stderr for plain headless runs. MCP OAuth uses a loopback browser callback and PKCE. Use `--no-browser` to open the printed link yourself, `--scopes read,write` to request specific scopes, or `--client-id ID --port PORT` for a preregistered public client. Grants are scoped to the configured user server and URL. Supported refresh tokens are renewed when needed.

Archived roots and their subagent trees stay out of the normal picker and latest-session lookup. In the session browser, **Ctrl+A** archives or restores the selected root and **Ctrl+L** toggles the archived list. Archiving preserves the journal and does not interrupt running work.

In the trace viewer, select a session and branch, then select a step to see the original instruction, recorded output, and the agent’s next action. Use the timeline buttons to jump to a failure, timeout, or later user message. The viewer reads persisted root sessions in the current workspace.

The Possible problems list flags steps worth checking first: failed turns, errors, calls that never ran (rejected, malformed or unknown), cells that finished OK although an SDK call inside failed, the same failure three times in a turn, identical code retried after it failed, an answer given right after a failure, truncated output that was never read, kernel crashes, and user rewinds, interruptions or mid-turn corrections. A Python step lists the SDK calls it made (`sh.run`, `edit`, `fs`, `rlm` and others) with their exit codes; output is not recorded. Sessions recorded before these events existed show fewer problems.

Select a compaction to compare the size and makeup of the model history with the summary that replaced it. Follow the links to earlier user messages or the first agent action under that summary. New records include the trigger, any requested focus, and token usage when the provider reports it. For older sessions the viewer reconstructs history sizes from journal entries. Branch token totals count recorded model usage along the selected branch. History size is measured in bytes and excludes inline image data.

With `/loop Check the build`, the model checks now and chooses a delay of 1–60 minutes or stops when the work is done. Fixed intervals accept seconds, minutes, hours, and days (`s`, `m`, `h`, `d`) and start counting again after each run finishes. A busy session runs the check when it next becomes idle.

A bare `/loop` or `/loop 15m` uses the first available instructions from `.pylon/loop.md`, `.claude/loop.md`, or `$PYLON_HOME/loop.md` (default `~/.pylon/loop.md`). Each iteration rereads the file. With no file, Pylon checks unfinished work, pending reviews, and failing checks. Loops belong to the local daemon session and can continue after the TUI detaches. They expire after 30 days. Use `/schedule list` to see the job ID and next run, `/schedule pause ID` to pause, or `/schedule remove ID` to cancel.

The feature comparison is under **技术调研分析 → Prime Agent 与 Pylon 功能对照** in the project site at `#research/agent-parity`. The [Prime Agent source review](docs/prime-agent-parity.md) covers local multi-agent workflows and their limits. See [workspace instructions and skills](docs/workspace-customization.md) and [local Factory machines](docs/local-factory.md) for runnable examples.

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
