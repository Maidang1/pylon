# AGENTS.md

## Project Context
`pylon` is a local single-user PTC-first coding agent prototype:
- TUI client: Zig 0.17.1 with the native OpenTUI module (`zig/clients/tui/`)
- CLI launcher, headless commands, ACP, RPC and trace viewer: Zig (`zig/clients/{cli,acp,trace}/`, entrypoint `zig/cli_main.zig`); installed commands do not require Bun
- TypeScript remains only in development tests/build tooling and the separate documentation site
- Daemon: Zig 0.17.1 (`zig/daemon/`) hosts the engine (`zig/engine/`); shared protocol and I/O live under `zig/core/`
- Execution kernel: Python 3.12 async REPL (`python/ptc_worker/`)

## Core Engineering Rule: 不要过度防御 (Do Not Over-Defend)
- **Design around real usage scenarios**, not hypothetical high-concurrency production traffic or adversarial failure modes.
- **Avoid speculative defenses and premature optimizations**: do not add byte-offset caches, custom debouncers, eviction policies, or complex recovery paths for implausible local failures (e.g., mid-file bit-rot in a local append-only log, untrusted binary snapshots inside an owner-only `~/.pylon` directory).
- **Be honest on real failure paths**: when a realistic failure occurs (e.g., `dill` is not installed, workspace is too large for shadow git, a pruned kernel snapshot is gone, file restore fails), report the real state clearly to the user and model instead of faking success.
- **Verify real paths with tests**: cover the main user flows with focused unit and E2E tests rather than piling up speculative defensive branches.

## Build & Test Commands
```bash
bun run build:zig   # Rebuild native CLI, TUI and daemon before running bun test
bun run test:zig    # Zig unit tests
bun run test:py     # Python kernel & snapshot tests
bun test            # End-to-end daemon + UI tests
bun run typecheck   # TypeScript typecheck
```
