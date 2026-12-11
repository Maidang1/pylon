# Native CLI

`../../cli_main.zig` builds `pylon-agent`. Installed commands run in Zig, not Bun or a JavaScript engine. Interactive launches replace the foreground process with `pylon-tui`, retaining its PID, terminal and exit status.

## Modules and interfaces

The shared `../shared/client.zig` module provides the command adapters with a `Context` and an NDJSON `Connection`. `../shared/paths.zig` is the shared CLI/TUI daemon lifecycle module: environment paths, detached startup, and verified stale-process shutdown. Command adapters expose `run(ctx, args)`; command parsing, validation and output formatting remain local to each implementation.

- `commands.zig`, `tasks.zig`, `inspect.zig`: sessions, archives, goals/schedules/loops, model/skill/prompt inspection and Git diff/review.
- `streaming.zig`, `streaming_factory.zig`: headless turns and local Factory validation/execution. Headless exit codes are completed `0`, failed `1`, interrupted `130`; noninteractive approval is rejected.
- `rpc.zig`, `../acp/acp.zig`: raw NDJSON and ACP v1 stdio adapters. RPC drains pending events before EOF; ACP handles editor permissions, cancellation and session replay.
- `manage*.zig`: command adapters for the offline services in `../../engine/extensibility/management/`. Writes use a management lock and atomic JSON replacement; package updates protect locally edited resources and roll back failed mutations.
- `host.zig`: daemon diagnostics, npm update, isolated doctor checks. PID ownership is verified before shutdown; status probes do not start a daemon.
- `../trace/trace.zig`, `../trace/trace_history.zig`, `../trace/trace_problems.zig`: read-only trace reconstruction, problem scans and a loopback HTTP viewer. `../trace/trace_assets/` is embedded browser HTML/JS/CSS, not a TypeScript runtime. Trace queries do not restart a stale daemon.
- `embedded.zig`: release payload extraction under `$PYLON_HOME/runtime/<buildId>`. The default manifest is empty for development; release builds embed daemon/TUI binaries and Python worker files. `--help` and `--version` do not extract files.

## Development and distribution

`bun run build:zig` builds all three native executables. `bun start` runs the built CLI and `bun dev` rebuilds first. `bun run test:cli` runs native CLI tests; `bun test` drives real native processes and protocol peers. `tests/helpers/` contains test-only TypeScript clients, never shipped runtime code.

`bun run build` assembles a generated Zig asset manifest and compiles a standalone binary. npm platform packages contain that executable; the npm Node wrapper only selects and executes the platform payload. Python 3.12 remains required on the host. TypeScript/Bun remain build/test tools and power the separate documentation site.
