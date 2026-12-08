# scripts/npm

## Overview
Packaging, CLI dispatch, and npm publishing scripts for distributing `@madinah/pylon-agent` across supported native platforms (`darwin-arm64`, `darwin-x64`, `linux-arm64`, `linux-x64`). The platform packages contain a standalone Zig launcher with embedded daemon, TUI, and Python worker source. Bun is needed only while building releases, never when running an installed package. Python 3.12 remains a host prerequisite. `cli.cjs` acts as the published Node wrapper entrypoint that resolves and executes the matching platform binary package, `pack.mjs` assembles and packs the wrapper and platform `.tgz` tarballs, and `publish.sh` idempotently publishes those tarballs to npm.

## Interface
- `[cli.cjs:run]`: Entrypoint function (executed at module top level to set `[cli.cjs:process.exitCode]`) that forwards CLI arguments `process.argv.slice(2)` to the resolved platform binary `${name}-${process.platform}-${process.arch}/bin/pylon-agent` and returns its exit status (or `1` on error/missing status).
- `[pack.mjs:process.argv]`: Accepts 3 required positional CLI arguments (`<version> <binaries-dir> <output-dir>`); throws an `Error` with usage text if any argument is falsy.
- `[pack.mjs:pack]`: Function `(directory, manifest)` that writes `package.json` into `directory` and runs `npm pack` targeting `tarballsDir`.
- `[publish.sh:version]`: Required positional argument `$1` accepting a strict semver string `MAJOR.MINOR.PATCH[-PRERELEASE]`.
- `[publish.sh:--run]`: Optional mode for `$2` that requires a numeric GitHub Actions run ID in `$3` and downloads the `npm-tarballs` artifact from `Maidang1/pylon` instead of reading a local tarball directory in `$2`.

## Invariants
- `[cli.cjs:platformPackage]`: Constructed as `${name}-${process.platform}-${process.arch}` using `name`, `optionalDependencies`, and `version` loaded from sibling `./package.json`.
- `[cli.cjs:run]`: Fails with exit code `1` before spawning if `platformPackage` is not a key in `optionalDependencies`, or if `require.resolve` raises `MODULE_NOT_FOUND` (rethrows non-`MODULE_NOT_FOUND` errors); re-signals `process.pid` via `process.kill` if the child binary terminates due to `result.signal`.
- `[pack.mjs:targets]`: Hardcoded target matrix `["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]`; platform manifests include `os: [os]`, `cpu: [cpu]`, and `libc: ["glibc"]` only when `os === "linux"`.
- `[pack.mjs:name]`: Package scope/name is fixed to `@madinah/pylon-agent`, with platform packages named `@madinah/pylon-agent-${target}` and the CLI wrapper package exposing bin `pylon-agent` -> `cli.cjs` with `optionalDependencies` pinned to exact `version`.
- `[publish.sh:set]`: Runs under `set -euo pipefail`.
- `[publish.sh:dist_tag]`: Sets npm dist-tag to `next` when `version` contains `-` (prerelease), otherwise `latest`.
- `[publish.sh:suffixes]`: Requires all 5 tarballs (`-darwin-arm64`, `-darwin-x64`, `-linux-arm64`, `-linux-x64`, `''`) named `madinah-pylon-agent${suffix}-${version}.tgz` to exist before attempting any publish.
- `[publish.sh:published_integrity]`: Idempotency check against `https://registry.npmjs.org`: if `package@version` exists, its `dist.integrity` must equal the local `sha512-<base64>` digest (otherwise exits `1`); only `E404` or `ETARGET` (or empty stderr) from `npm view` is treated as unpublished.

## Side Effects
- `[cli.cjs:run]`: Replaces the Node process with the native binary via `process.execve` when available; older Node versions spawn with `{ stdio: "inherit" }` and forward terminal signals. Reports errors to stderr, propagates exit status, and re-signals itself if the child was terminated by a signal.
- `[pack.mjs:mkdirSync]`: Creates `${outputDir}/tarballs`, `${outputDir}/packages/${target}/bin`, and `${outputDir}/packages/cli` recursively on disk.
- `[pack.mjs:copyFileSync]`: Copies `${binariesDir}/pylon-agent-${target}` into each target `bin/pylon-agent`, `./cli.cjs` into `cli/cli.cjs`, and `../../README.md` into `cli/README.md`.
- `[pack.mjs:chmodSync]`: Sets mode `0o755` on every copied `bin/pylon-agent` and `cli/cli.cjs`.
- `[pack.mjs:pack]`: Writes `package.json` into each package staging directory and invokes `npm pack` via `execFileSync` to emit `.tgz` archives into `${outputDir}/tarballs`.
- `[publish.sh:scratch]`: Creates a temporary directory via `mktemp -d` (deleted on `EXIT` via `trap`) and writes `npm view` stderr to `$scratch/lookup-error`.
- `[publish.sh:--run]`: Executes `gh run download` to fetch `npm-tarballs` into `$scratch/tarballs`.
- `[publish.sh:npm]`: Queries `https://registry.npmjs.org` via `npm view` and publishes missing packages via `npm publish ... --access public --tag "$dist_tag"`.

## Release assembly
- `bun run build -- --version <version> --outfile dist/pylon-agent-<target>` builds native payloads and generates a Zig `@embedFile` manifest, then compiles the standalone launcher with `zig build cli -Dembedded-assets=<manifest>`.
- `--skip-zig` reuses existing daemon/TUI payloads but still compiles the launcher with the new manifest.
- At runtime the launcher atomically extracts payloads to `<PYLON_HOME>/runtime/<buildId>` and reuses them on subsequent launches. `--version` and `--help` do not extract anything.
- Platform packages retain their existing names, `os`/`cpu`/glibc restrictions, and exact-version optional dependencies. No install scripts or runtime downloads are needed.

## Verification
- Run: `bun test tests/native-launcher.test.ts`
- Run: `node --test scripts/npm/cli.test.mjs`
- The release workflow smoke-tests standalone and npm-installed commands without Bun on PATH.
