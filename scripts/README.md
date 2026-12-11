# Build and distribution tools

These scripts are development tools. Installed Pylon commands run as native Zig executables and do not require Bun.

## Standalone build

`bun run build -- --version <version> --outfile dist/pylon-agent` runs `build-release.ts`:

1. Prepare the pinned native OpenTUI dependency and build `pylond` and `pylon-tui`.
2. Hash the payload binaries and sorted Python worker sources into a build ID.
3. Copy payloads beside a generated Zig `embedded_assets` manifest under `node_modules/.cache/pylon-build`.
4. Compile `zig/cli_main.zig` with `zig build cli -Dembedded-assets=<manifest>` into a separate build prefix and copy the standalone executable to the output path.

`--skip-zig` reuses the existing daemon/TUI payloads, but still compiles the CLI to embed the requested version and current payloads. `--optimize debug` is useful for packaging tests. The build embeds Git history for the TUI changelog. Release extraction is implemented in `zig/clients/cli/embedded.zig`; no TypeScript source or JavaScript engine is bundled.

## Local development

`hot-reload.sh` builds native binaries, runs the daemon and restarts the native foreground CLI when Zig sources change. It manages watcher/process PID files and a reload flag; daemon logs are written under the configured Pylon home. See the script's help for modes.

`prepare-opentui.sh` fetches the pinned source archive, or reads `PYLON_OPENTUI_ARCHIVE` for offline builds. Generated dependency sources stay in `.cache/`.

## npm

See [npm/README.md](npm/README.md) for platform package layout, packing and publication. The Node wrapper selects a native payload; standalone binaries can also run without Node. The release workflow checks both paths with Bun removed from PATH. Packaging does not itself publish anything.

## Checks

- `bun run build:zig && bun run test:zig`
- `bun test tests/native-launcher.test.ts`
- `node --test scripts/npm/cli.test.mjs`
- `bun run typecheck`
