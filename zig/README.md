# zig

## Modules

Three native module roots build the daemon, CLI and TUI. The client binaries communicate with the daemon over a Unix socket. The engine runs Python cells in a persistent REPL.

| Directory | Responsibilities |
|---|---|
| [core](core) | NDJSON schema and version handling, Git, subprocesses, filesystem and text handling |
| [engine](engine) | Runtime, sessions and their journals, agent loop, Python kernel, LLM and MCP transports, policy and extensions |
| [daemon](daemon) | Process startup and shutdown, socket connections, subscriptions and command dispatch |
| [clients](clients) | CLI, ACP bridge, TUI and trace viewer |

## Interface
- `[build.zig:build]`: Defines the `pylond` executable (`zig-out/bin/pylond`) rooted at `main.zig` with `link_libc = true`, the `pylon-agent` executable rooted at `cli_main.zig`, and the `pylon-tui` executable rooted at `tui_main.zig`. The `test` step runs all three suites; `test-cli` and `test-tui` run individual client suites. The `cli` step installs only the CLI; `-Dembedded-assets=<manifest.zig>` supplies standalone release payloads.
- `[daemon/main.zig:main]` & `[daemon/main.zig:comptime]`: Daemon entrypoint accepting `--socket <path>`, `--home <dir>`, `--workspace <dir>`, and `--python-script <path>` (reading `HOME`, `PYLON_HOME`, `PYLON_PROVIDER`, `PYLON_SANDBOX`); force-imports child modules so `zig build test` includes their unit tests.
- `[engine/runtime.zig:Paths]`, `[engine/runtime.zig:PublishFn]`, `[engine/runtime.zig:PublishWorkspaceFn]`, `[engine/runtime.zig:LlmSettings]`, & `[engine/runtime.zig:Workspace]`: Runtime path config, non-blocking publish callbacks, owned LLM config snapshot, and per-workspace bundle (`HarnessManager`, `ShadowGit`, `*McpRegistry`).
- `[engine/runtime.zig:Runtime]` & `[engine/runtime.zig:patchConfigJson]`: Process-wide coordinator (`init`, `deinit`, `workspace`, `getEnv`, `sandboxProfile`, `isStopping`, `publish`, `publishWorkspace`, `nowMs`, `llmSnapshot`, `configSnapshotJson`, `parseReasoningEffort`, `parseTier`, `parseProvider`, `updateLlmConfig`, `updateProviderConfig`, `setSkillVisibilityConfig`, `saveMcpTrust`, `setMcpServerEnabledConfig`) and atomic JSON config patcher.
- Subpackages:
  - [engine/agent/README.md](engine/agent/README.md) — Agent model/turn loop, mid-turn steering, safety reviewer, side consultation, UTC cron, long tasks, and quality gates.
  - [./daemon/README.md](./daemon/README.md) — Unix domain socket RPC `DaemonServer` and client connection management.
  - [engine/extensibility/harness/README.md](engine/extensibility/harness/README.md) — Hierarchical `AGENTS.md`/`CLAUDE.md`/rules context loader, skill discovery/rendering, harness manager, and refinement revisions.
  - [engine/llm/README.md](engine/llm/README.md) — Streaming OpenAI Responses and Anthropic Messages clients, SSE reader, and model catalog lookup.
  - [engine/mcp/README.md](engine/mcp/README.md) — MCP server registry, trust, JSON-RPC 2.0 pending table, and stdio/HTTP transports.
  - [engine/policy/README.md](engine/policy/README.md) — Host tool permission policy (`plan`, `ask`, `auto_edit`, `auto`, `full_access`) and symlink-safe path resolution.
  - [core/protocol/README.md](core/protocol/README.md) — NDJSON envelope framing, UTF-8–safe JSON string escaping, `JsonObject`, and `PermissionMode`/`ApprovalDecision` enums.
  - [engine/kernel/README.md](engine/kernel/README.md) — Python PTC kernel stdio bridge, `dill` snapshotting, unified diff, process-group shell runner, and host tool dispatcher.
  - [engine/agent/rlm/README.md](engine/agent/rlm/README.md) — RLM subagent scheduler, factory/fork workers, background shell tasks, and descendant journal reconstruction.
  - [engine/policy/sandbox/README.md](engine/policy/sandbox/README.md) — Platform `bwrap`/`sandbox-exec` detection and command wrapping.
  - [engine/session/README.md](engine/session/README.md) — Session lifecycle, branching JSONL journal, actions/messages/tree, rewind/shadow git, archive export/import, and durable store.
  - [core/README.md](core/README.md) — Shared Git, filesystem, subprocess and text primitives, and the detached worker `TaskGroup` tracker.

## Invariants
- `[daemon/main.zig:lockHome]` & `[daemon/main.zig:main]`: Only one `pylond` process may own a `home_dir` at a time via non-blocking `flock(LOCK_EX | LOCK_NB)` on `<home_dir>/pylond.lock` (`error.HomeLocked`); shutdown follows the strict order: clear `signal_target`, `srv.requestStop()`, `srv.closeAllClients()`, `rt.deinit()`, then `srv.deinit()`.
- `[engine/runtime.zig:Runtime.init]`: `Runtime` must be initialized in place and remain pinned in memory because `RlmScheduler` and `SessionManager` hold pointers back to `self`.
- `[engine/runtime.zig:Runtime.deinit]`: Enforces strict teardown order: set `stopping` (`.release`), `tasks.close()`, `sessions.interruptAll()`, `scheduler.killAll()`, `ws.mcp.shutdown()` per workspace, `sessions.stopKernels()` (before `tasks.wait()` so kernel reader threads exit), `tasks.wait()`, then deinit `sessions`, `scheduler`, `workspaces`, `store`, `claude_home`, and `llm_settings`.
- `[engine/runtime.zig:PublishFn]` & `[engine/runtime.zig:Runtime.workspace]`: `publish_fn` must never block on network I/O; workspace lookup/creation is serialized by `workspace_mutex` and appends the initialized `Workspace` before calling `ws.mcp.startAll()`.
- `[engine/runtime.zig:Runtime.llmSnapshot]`, `[engine/runtime.zig:Runtime.loadPersistedConfig]`, `[engine/runtime.zig:Runtime.setMcpServerEnabledConfig]`, & `[engine/runtime.zig:patchConfigJson]`: `config_mutex` serializes `llm_settings` and config file mutations; `getEnv` returns `null` for env names `>= 256` bytes when `environ_map` is null; `patchConfigJson` caps reads at `1 MiB`, treats `FileNotFound` as `{}`, preserves unrelated keys, and writes user `<home_dir>/config.json` with `0o600` permissions.

## Side Effects
- `[build.zig:build]`: Compiles and installs `zig-out/bin/pylond` linked against libc.
- `[daemon/main.zig:lockHome]`, `[daemon/main.zig:installSignalHandlers]`, `[daemon/main.zig:findPythonScript]`, & `[daemon/main.zig:main]`: Creates `home_dir`, opens/locks `<home_dir>/pylond.lock` (`0o600`), installs `SIGTERM`/`SIGINT`/`SIGHUP` handlers, stats `python/ptc_worker/runtime.py`, detects sandboxing, and binds/serves the Unix domain socket via `DaemonServer`.
- `[engine/runtime.zig:Runtime.init]`, `[engine/runtime.zig:Runtime.workspace]`, `[engine/runtime.zig:Runtime.getEnv]`, `[engine/runtime.zig:Runtime.publish]`, & `[engine/runtime.zig:patchConfigJson]`: Initializes `SessionStore` on disk, starts per-workspace `HarnessManager`/`ShadowGit`/`McpRegistry` (spawning MCP servers), reads process environment variables, dispatches frames to daemon clients, and atomically reads/writes `<home_dir>/config.json`, `<workspace>/.pylon/settings.json`, and `<workspace>/.mcp.json`.

## Verification
- Run: `bun run test:zig` (or `bun run test:tui` for the terminal client)
