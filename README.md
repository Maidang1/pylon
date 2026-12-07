# pylon

## Install

```bash
npm install -g @madinah/pylon-agent
pylon-agent doctor
pylon-agent
```

Run `pylon-agent update` to install the latest global npm release and restart the daemon. Finish active tasks and close open TUI clients before updating. The command respects `PYLON_HOME` and `PYLON_SOCK`.

For a one-off run, use `npx @madinah/pylon-agent`. npm installs the binary for your architecture on macOS or glibc-based Linux, with arm64 and x64 builds available. Keep `python3` on `PATH` for the embedded PTC kernel.

## Local workflows

| Task | Entry point |
| --- | --- |
| Poll a build immediately and then every 5 minutes | `/loop 5m Check the build` or `/loop Check the build every 5 minutes` |

With `/loop Check the build`, the model checks now and chooses a delay of 1–60 minutes or stops when the work is done. Fixed intervals accept seconds, minutes, hours, and days (`s`, `m`, `h`, `d`) and start counting again after each run finishes. A busy session runs the check when it next becomes idle.

A bare `/loop` or `/loop 15m` uses the first available instructions from `.pylon/loop.md`, `.claude/loop.md`, or `$PYLON_HOME/loop.md` (default `~/.pylon/loop.md`). Each iteration rereads the file. With no file, Pylon checks unfinished work, pending reviews, and failing checks. Loops belong to the local daemon session and can continue after the TUI detaches. They expire after 30 days. Use `/schedule list` to see the job ID and next run, `/schedule pause ID` to pause, or `/schedule remove ID` to cancel.

## Develop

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
