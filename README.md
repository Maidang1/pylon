# pylon

## Install

```bash
npm install -g @madinah/pylon-agent
pylon-agent doctor
pylon-agent
```

Run `pylon-agent update` to install the latest global npm release and restart the daemon. Finish active tasks and close open TUI clients before updating. The command respects `PYLON_HOME` and `PYLON_SOCK`.

For a one-off run, use `npx @madinah/pylon-agent`. npm installs the binary for your architecture on macOS or glibc-based Linux, with arm64 and x64 builds available. Keep `python3` on `PATH` for the embedded PTC kernel.

## Use Anthropic Messages

Pylon defaults to Responses. To start a daemon with Anthropic Messages, set these variables in the shell that starts it. Replace the example value with your API key.

```bash
export PYLON_PROVIDER=anthropic
export ANTHROPIC_API_KEY='<your-api-key>'
pylon-agent
```

| Optional variable | Pylon default | What it selects |
| --- | --- | --- |
| `ANTHROPIC_BASE_URL` | `https://api.anthropic.com/v1` | Versioned API base. Pylon appends `/messages` or `/models`. |
| `ANTHROPIC_MODEL` | `claude-sonnet-4-6` | Model ID for Messages requests. |

A saved `provider` in `$PYLON_HOME/config.json` (normally `~/.pylon/config.json`) takes precedence over `PYLON_PROVIDER`. Older files containing `base_url`, `model`, or `api_key` without a provider select Responses. To switch an existing daemon, use `/config` to select Anthropic and enter its key, then `/models` to choose a model. Model discovery reuses credentials only for the same provider and base URL.

For Anthropic, `/effort default` leaves thinking up to the model and `/effort none` disables it. The levels `low`, `medium`, `high`, `xhigh`, and `max` request adaptive thinking with the selected effort. Support varies by model. `/tier auto` uses the API default and `/tier default` requests `standard_only`.

## Local workflows

| Task | Entry point |
| --- | --- |
| Run one turn from a script | `pylon-agent exec --jsonl "summarize the staged changes"` |
| Inspect execution history in a local browser | `pylon-agent trace` (use `--no-open` to print the URL only) |
| List likely agent mistakes across sessions | `pylon-agent trace scan` (add `--json` for scripts) |
| Reopen a conversation | `pylon-agent session list`, then `pylon-agent resume ID` |
| Continue in an isolated checkout | `pylon-agent --worktree review` |
| Review the current diff | `/review` in the TUI, or `pylon-agent review` |
| Investigate another line of thought | `/tree` lists turns, `/fork --turn ID` starts before a turn, and `/tree ID` continues after it |
| Keep working until a check passes | `/goal --turns 4 Fix the failing tests --gate bun test` |
| Poll a build immediately and then every 5 minutes | `/loop 5m Check the build` or `/loop Check the build every 5 minutes` |
| Run a prompt on weekdays at 09:30 UTC | `/schedule cron 30 9 * * MON-FRI Summarize pending changes` |
| Connect an ACP editor | Configure the local agent command as `pylon-agent acp` |

In the trace viewer, select a session and branch, then select a step to see the original instruction, recorded output, and the agent’s next action. Use the timeline buttons to jump to a failure, timeout, or later user message. The viewer reads persisted root sessions in the current workspace.

The Possible problems list flags steps worth checking first: failed turns, errors, calls that never ran (rejected, malformed or unknown), cells that finished OK although an SDK call inside failed, the same failure three times in a turn, identical code retried after it failed, an answer given right after a failure, truncated output that was never read, kernel crashes, and user rewinds, interruptions or mid-turn corrections. A Python step lists the SDK calls it made (`sh.run`, `edit`, `fs`, `rlm` and others) with their exit codes; output is not recorded. Sessions recorded before these events existed show fewer problems.

Select a compaction to compare the size and makeup of the model history with the summary that replaced it. Follow the links to earlier user messages or the first agent action under that summary. New records include the trigger, any requested focus, and token usage when the provider reports it. For older sessions the viewer reconstructs history sizes from journal entries. Branch token totals count recorded model usage along the selected branch. History size is measured in bytes and excludes inline image data.

With `/loop Check the build`, the model checks now and chooses a delay of 1–60 minutes or stops when the work is done. Fixed intervals accept seconds, minutes, hours, and days (`s`, `m`, `h`, `d`) and start counting again after each run finishes. A busy session runs the check when it next becomes idle.

A bare `/loop` or `/loop 15m` uses the first available instructions from `.pylon/loop.md`, `.claude/loop.md`, or `$PYLON_HOME/loop.md` (default `~/.pylon/loop.md`). Each iteration rereads the file. With no file, Pylon checks unfinished work, pending reviews, and failing checks. Loops belong to the local daemon session and can continue after the TUI detaches. They expire after 30 days. Use `/schedule list` to see the job ID and next run, `/schedule pause ID` to pause, or `/schedule remove ID` to cancel.

The feature comparison is under **技术调研分析 → Prime Agent 与 Pylon 功能对照** in the project site at `#research/agent-parity`. It links the upstream sources and explains the implementation status and trade-offs. See [workspace instructions and skills](docs/workspace-customization.md) and [local Factory machines](docs/local-factory.md) for runnable examples.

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
