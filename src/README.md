# Bun launcher and command clients (`src`)

The interactive TUI lives entirely in [`zig/tui/`](../zig/tui/). There is no React/OpenTUI JS renderer or legacy TUI fixture in this package.

## Entry point

[`index.ts`](index.ts) handles CLI arguments, selects the development or embedded runtime, and uses `process.execve` to hand interactive sessions to `pylon-tui` (with `--session <id>` when resuming). It supplies the daemon/worker paths and changelog through the environment. Startup errors go to stderr.

## Remaining TypeScript dependencies

These are active implementations, not unused TUI code. Removing them requires migrating their functionality first:

| Area | Sources | Callers / purpose |
| --- | --- | --- |
| Launcher and runtime extraction | `index.ts`, `client/embedded-{assets,runtime}.ts` | Development and packaged CLI startup; release assets |
| Command-line clients | `client/cli.ts`, `headless-cli.ts`, `session-cli.ts`, `task-cli.ts`, `factory-cli.ts`, `inspect-cli.ts`, `manage-*.ts` | Headless turns, sessions, tasks, factory, MCP/package management, diagnostics and updates |
| Daemon transport | `client/daemon-client.ts`, `protocol.ts` | Unix-socket NDJSON for CLI clients and integration tests |
| Editor / stdio bridges | `client/acp.ts`, `rpc-cli.ts` | ACP (using `@agentclientprotocol/sdk`) and raw RPC |
| Trace inspection | `trace/` | Trace reconstruction, scanning and HTTP viewer (browser assets are HTML/JS) |
| Shared CLI helpers | `client/workspace-tools.ts`, `long-tasks.ts`, `task-commands.ts`, `daemon-diagnostics.ts`, `build-history.ts`, `release-check.ts` | Still used by the commands and release tooling above |

Outside `src/`, [`scripts/build-release.ts`](../scripts/build-release.ts) still uses Bun to compile the launcher and embed `pylon-tui`, `pylond` and the Python worker. The Bun integration tests are also TypeScript. [`site/`](../site/) is a separate React/TypeScript documentation package, not part of the agent runtime.

The native TUI and daemon do not import or execute TypeScript. Their build uses the pinned upstream OpenTUI **Zig module**, not the removed `@opentui/core` / `@opentui/react` npm packages. The normal `pylon-agent` launcher and release tooling still depend on Bun; this repository is not yet fully TS-free.

## Verification

- `bun run build:zig` before running integration tests.
- `bun run test:tui` exercises the native input, state, commands and rendering implementation.
- `bun test tests/native-tui.test.ts tests/native-launcher.test.ts` exercises the real terminal and development/packaged handoff.
- `bun test && bun run typecheck` covers the remaining CLI, transport and daemon integration paths.
