# zig

## Overview
Zig 0.17.1 builds the `pylon-agent` CLI, interactive `pylon-tui` client and `pylond` daemon. [CLI modules](cli/README.md) cover headless turns, sessions/tasks, ACP/RPC, management, diagnostics and the trace viewer. The client uses the official OpenTUI module and speaks NDJSON over the daemon socket. [Terminal client](tui/main.zig)

The daemon includes the executable (`zig-out/bin/pylond`), process-wide `Runtime` coordinator, CLI/signal/flock startup lifecycle, and 12 subsystem packages covering the RPC server, agent loop, LLM clients, PTC kernel bridge, RLM scheduler, MCP client/registry, harness/skills, policy, sandbox, session storage/rewind, protocol frames, and thread utilities.

## Interface
- `[build.zig:build]`: Defines the `pylond` executable (`zig-out/bin/pylond`) rooted at `main.zig` with `link_libc = true`, the `pylon-agent` executable rooted at `cli_main.zig`, and the `pylon-tui` executable rooted at `tui_main.zig`. The `test` step runs all three suites; `test-cli` and `test-tui` run individual client suites. The `cli` step installs only the CLI; `-Dembedded-assets=<manifest.zig>` supplies standalone release payloads.
- `[main.zig:main]` & `[main.zig:comptime]`: Daemon entrypoint accepting `--socket <path>`, `--home <dir>`, `--workspace <dir>`, and `--python-script <path>` (reading `HOME`, `PYLON_HOME`, `PYLON_PROVIDER`, `PYLON_SANDBOX`); force-imports child modules so `zig build test` includes their unit tests.
- `[runtime.zig:Paths]`, `[runtime.zig:PublishFn]`, `[runtime.zig:PublishWorkspaceFn]`, `[runtime.zig:LlmSettings]`, & `[runtime.zig:Workspace]`: Runtime path config, non-blocking publish callbacks, owned LLM config snapshot, and per-workspace bundle (`HarnessManager`, `ShadowGit`, `*McpRegistry`).
- `[runtime.zig:Runtime]` & `[runtime.zig:patchConfigJson]`: Process-wide coordinator (`init`, `deinit`, `workspace`, `getEnv`, `sandboxProfile`, `isStopping`, `publish`, `publishWorkspace`, `nowMs`, `llmSnapshot`, `configSnapshotJson`, `parseReasoningEffort`, `parseTier`, `parseProvider`, `updateLlmConfig`, `updateProviderConfig`, `setSkillVisibilityConfig`, `saveMcpTrust`, `setMcpServerEnabledConfig`) and atomic JSON config patcher.
- Subpackages:
  - [`./agent/README.md`](./agent/README.md) — Agent model/turn loop, mid-turn steering, safety reviewer, side consultation, UTC cron, long tasks, and quality gates.
  - [`./daemon/README.md`](./daemon/README.md) — Unix domain socket RPC `DaemonServer` and client connection management.
  - [`./harness/README.md`](./harness/README.md) — Hierarchical `AGENTS.md`/`CLAUDE.md`/rules context loader, skill discovery/rendering, harness manager, and refinement revisions.
  - [`./llm/README.md`](./llm/README.md) — Streaming OpenAI Responses and Anthropic Messages clients, SSE reader, and model catalog lookup.
  - [`./mcp/README.md`](./mcp/README.md) — MCP server registry, trust, JSON-RPC 2.0 pending table, and stdio/HTTP transports.
  - [`./policy/README.md`](./policy/README.md) — Host tool permission policy (`plan`, `ask`, `auto_edit`, `auto`, `full_access`) and symlink-safe path resolution.
  - [`./protocol/README.md`](./protocol/README.md) — NDJSON envelope framing, UTF-8–safe JSON string escaping, `JsonObject`, and `PermissionMode`/`ApprovalDecision` enums.
  - [`./ptc/README.md`](./ptc/README.md) — Python PTC kernel stdio bridge, `dill` snapshotting, unified diff, process-group shell runner, and host tool dispatcher.
  - [`./rlm/README.md`](./rlm/README.md) — RLM subagent scheduler, factory/fork workers, background shell tasks, and descendant journal reconstruction.
  - [`./sandbox/README.md`](./sandbox/README.md) — Platform `bwrap`/`sandbox-exec` detection and command wrapping.
  - [`./session/README.md`](./session/README.md) — Session lifecycle, branching JSONL journal, actions/messages/tree, rewind/shadow git, archive export/import, and durable store.
  - [`./util/README.md`](./util/README.md) — Detached worker `TaskGroup` tracker.

## Invariants
- `[main.zig:lockHome]` & `[main.zig:main]`: Only one `pylond` process may own a `home_dir` at a time via non-blocking `flock(LOCK_EX | LOCK_NB)` on `<home_dir>/pylond.lock` (`error.HomeLocked`); shutdown follows the strict order: clear `signal_target`, `srv.requestStop()`, `srv.closeAllClients()`, `rt.deinit()`, then `srv.deinit()`.
- `[runtime.zig:Runtime.init]`: `Runtime` must be initialized in place and remain pinned in memory because `RlmScheduler` and `SessionManager` hold pointers back to `self`.
- `[runtime.zig:Runtime.deinit]`: Enforces strict teardown order: set `stopping` (`.release`), `tasks.close()`, `sessions.interruptAll()`, `scheduler.killAll()`, `ws.mcp.shutdown()` per workspace, `sessions.stopKernels()` (before `tasks.wait()` so kernel reader threads exit), `tasks.wait()`, then deinit `sessions`, `scheduler`, `workspaces`, `store`, `claude_home`, and `llm_settings`.
- `[runtime.zig:PublishFn]` & `[runtime.zig:Runtime.workspace]`: `publish_fn` must never block on network I/O; workspace lookup/creation is serialized by `workspace_mutex` and appends the initialized `Workspace` before calling `ws.mcp.startAll()`.
- `[runtime.zig:Runtime.llmSnapshot]`, `[runtime.zig:Runtime.loadPersistedConfig]`, `[runtime.zig:Runtime.setMcpServerEnabledConfig]`, & `[runtime.zig:patchConfigJson]`: `config_mutex` serializes `llm_settings` and config file mutations; `getEnv` returns `null` for env names `>= 256` bytes when `environ_map` is null; `patchConfigJson` caps reads at `1 MiB`, treats `FileNotFound` as `{}`, preserves unrelated keys, and writes user `<home_dir>/config.json` with `0o600` permissions.

## Side Effects
- `[build.zig:build]`: Compiles and installs `zig-out/bin/pylond` linked against libc.
- `[main.zig:lockHome]`, `[main.zig:installSignalHandlers]`, `[main.zig:findPythonScript]`, & `[main.zig:main]`: Creates `home_dir`, opens/locks `<home_dir>/pylond.lock` (`0o600`), installs `SIGTERM`/`SIGINT`/`SIGHUP` handlers, stats `python/ptc_worker/runtime.py`, detects sandboxing, and binds/serves the Unix domain socket via `DaemonServer`.
- `[runtime.zig:Runtime.init]`, `[runtime.zig:Runtime.workspace]`, `[runtime.zig:Runtime.getEnv]`, `[runtime.zig:Runtime.publish]`, & `[runtime.zig:patchConfigJson]`: Initializes `SessionStore` on disk, starts per-workspace `HarnessManager`/`ShadowGit`/`McpRegistry` (spawning MCP servers), reads process environment variables, dispatches frames to daemon clients, and atomically reads/writes `<home_dir>/config.json`, `<workspace>/.pylon/settings.json`, and `<workspace>/.mcp.json`.

## Verification
- Run: `bun run test:zig` (or `bun run test:tui` for the terminal client)
