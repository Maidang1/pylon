# scripts

## Overview
Build, release-packaging, and local development orchestration scripts for `pylon`. `build-release.ts` compiles the single-file `pylon-agent` executable (embedding `pylond`, `pylon-tui` and the `python/ptc_worker` runtime via Bun), `hot-reload.sh` manages live-reloading of the Zig daemon and native TUI during development, and `./npm/` handles cross-platform npm wrapper distribution and publishing.

## Interface
- `[build-release.ts:parseArgs]`: Accepts CLI flags `--version <value>`, `--outfile <value>` (default `dist/pylon-agent`), `--optimize <ReleaseSafe|ReleaseFast|Debug>` (default `ReleaseSafe`), and `--skip-zig`; throws on missing values, invalid `--optimize` modes, or unknown options.
- `[build-release.ts:defaultVersion]`: Resolves default version from `PYLON_VERSION` env var, falling back to `git describe --tags --always --dirty`, then `"dev"`.
- `[build-release.ts:main]`: Compiles `src/index.ts` via `Bun.build` into `--outfile` with `EMBEDDED_RUNTIME` (`version`, `history` via `readBuildHistory`, `buildId`, `daemonAssetPath`, `tuiAssetPath`, `pythonFiles`) and prints output path, size in MB, `version`, `buildId`, and `pyFiles` count.
- `[hot-reload.sh:--watch]`: Default mode (`--watch` or empty arg) invoking `run_watch_mode` to build Zig, restart `pylond`, poll `zig/` for changes, and run `bun src/index.ts` in a restart loop.
- `[hot-reload.sh:--once]`: Also `-1`; invokes `run_once_mode` to build Zig once, restart `pylond`, and signal any active managed native TUI session via `refresh_tui`.
- `[hot-reload.sh:--help]`: Also `-h`; prints `usage` to stdout and exits `0` (unrecognized flags print `usage` to stderr and exit `1`).
- `[hot-reload.sh:PYLON_HOME]`: Reads optional env overrides `PYLON_HOME` (default `$HOME/.pylon`), `PYLON_SOCK` (default `$PYLON_HOME/pylond.sock`), `PYLON_DAEMON_LOG` (default `$PYLON_HOME/pylond.log`), and `ZIG_WATCH_INTERVAL` (default `0.8`).
- `./npm/README.md`: Cross-platform npm CLI wrapper (`cli.cjs`), tarball packer (`pack.mjs`), and idempotent npm publisher (`publish.sh`) for `@madinah/pylon-agent`.

## Invariants
- `[build-release.ts:main]`: Requires both `pylond` and `pylon-tui` under `zig/zig-out/bin` after the Zig build step (or when `--skip-zig` is used) and throws if missing.
- `[build-release.ts:collectPythonFiles]`: Recursively gathers `.py` files under `python/ptc_worker` ignoring `__pycache__` and `.pyc`, normalizes paths to `/` and sorts them; `[build-release.ts:main]` requires `runtime.py` to be included.
- `[build-release.ts:main]`: Computes `buildId` as the 16-character hex prefix of SHA-256 over `pylond` bytes, `pylon-tui` bytes, followed by each sorted Python file's `relPath`, `\0`, and file contents; uses the `pylon-embed-runtime` plugin to redirect `./embedded-assets` imports from `embedded-runtime.ts` to the generated manifest, defines `process.env.NODE_ENV` as `"production"`, and exits non-zero if `zig build` or `Bun.build` fails.
- `[hot-reload.sh:zig_fingerprint]`: Fingerprints `*.zig` and `build.zig.zon` files up to `-maxdepth 4` in `zig/` (pruning `zig-out`, `.zig-cache` and `.cache`) using `stat -f '%m:%N'` and `shasum -a 256`.
- `[hot-reload.sh:build_zig]`: On `zig build` failure, logs the failure and returns `1` without stopping `pylond` or refreshing the native TUI.
- `[hot-reload.sh:stop_daemon]`: Targets PIDs from `${SOCKET_PATH}.pid` and `pgrep -f "pylond.*--socket[= ]${SOCKET_PATH}"`, sends `SIGTERM`, waits up to 2s (`20` x `0.1s`), then sends `SIGKILL` to survivors.
- `[hot-reload.sh:start_daemon]`: Requires executable `zig/zig-out/bin/pylond` and waits up to 3s (`30` x `0.1s`) for `$SOCKET_PATH` to appear as a Unix socket (`-S`) while checking process liveness.

## Side Effects
- `[build-release.ts:main]`: Runs `zig build -Dcpu=baseline -Doptimize=<mode>` in `zig/` unless `--skip-zig` is passed, producing `zig/zig-out/bin/pylond` and `zig/zig-out/bin/pylon-tui`; creates `node_modules/.cache/pylon-build/embedded-assets.generated.ts` and writes the compiled executable to `--outfile` (creating parent directories).
- `[hot-reload.sh:start_daemon]`: Creates `$PYLON_HOME` and `${TMPDIR:-/tmp}/pylon-hot-reload`, deletes `$SOCKET_PATH` and `${SOCKET_PATH}.pid` via `stop_daemon`, and launches `pylond` in the background via `nohup` appending logs to `$LOG_FILE`.
- `[hot-reload.sh:refresh_tui]`: Touches `${TMPDIR:-/tmp}/pylon-hot-reload/reload.flag` and sends `SIGTERM` to the PID stored in `bun.pid` to trigger a TUI restart.
- `[hot-reload.sh:run_watch_mode]`: Spawns `watch_zig_loop` in the background, writes `bun.pid` and manages `reload.flag`, runs `bun src/index.ts`, and installs `cleanup` on `EXIT`/`INT`/`TERM` to terminate the watcher and foreground TUI process and remove `bun.pid` and `reload.flag`.

## Verification
- Run: `bun test`
