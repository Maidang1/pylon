# pylon

Requires [Bun](https://bun.sh/) 1.3.14 or later. See the [OpenTUI runtime support documentation](https://opentui.com/docs/getting-started/runtime-support/) for platform requirements.

To install dependencies:

```bash
bun install
```

To run:

```bash
bun dev
```

To build the daemon (Zig 0.16) and run all tests:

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

## Release Binary

Prebuilt single binaries (`pylon-darwin-arm64`, `pylon-darwin-x64`, `pylon-linux-x64`, `pylon-linux-arm64`) are published on GitHub Releases when pushing a `v*` tag (e.g. `git tag v0.1.0 && git push origin v0.1.0`) or manually via **Actions -> Release Binary**:

```bash
chmod +x pylon-darwin-arm64
./pylon-darwin-arm64 doctor   # verifies python3, embedded pylond, and REPL runtime
./pylon-darwin-arm64
```

`python3` is still required in `PATH` to run the embedded PTC kernel.

To build a standalone single binary locally into `dist/pylon`:

```bash
bun run build
```

This project was created using `bun create tui`. [create-tui](https://github.com/msmps/create-tui) is the easiest way to get started with OpenTUI.
