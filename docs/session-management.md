# Session and schedule management

Use `pylon-agent list` (aliases `agents`, `sessions`) for the current workspace's live roots. Add `-a` or `--all` to include saved roots across the local daemon's workspaces. `pylon-agent session list` includes saved roots in the current workspace by default. `--archived` selects archived roots separately.

```sh
pylon-agent list -a --json
pylon-agent session status "Release review" --json
pylon-agent rename "Release review" "Release owner" --json
pylon-agent attach "Release owner"
pylon-agent stop "Release owner" --json
```

The JSON list is an array. A live row has `source: "active"`, `loaded: true` and status `running` or `idle`. A saved row has `source: "saved"`, `loaded: false` and status `inactive`. Listing saved conversations leaves them unloaded. Sessions with durable tasks can be active immediately after daemon startup. `stop` interrupts current work and preserves the journal. Bare `status` reports host services. Use `session status` for the latest session or `status AGENT` for a specific session.

Full IDs retain their existing lookup semantics. For names and abbreviations, use the target workspace. Exact, case-sensitive names take priority over abbreviated IDs. A live ID can be selected by a unique suffix (ignoring case and hyphens), a saved ID by a unique prefix. Ambiguous matches fail before mutation. Use a full ID to disambiguate. `latest` keeps its special meaning. `attach`, `resume`, `stop`, `rename` and scheduled prompts use the same name lookup. `session rename` remains available.

## Scheduled prompts

```sh
pylon-agent schedule add "Release owner" in 30 minutes -- Review the latest build
pylon-agent schedule --json add "Release owner" each 30s -- Check CI
pylon-agent schedule add "Release owner" '15 9 * * MON-FRI' -- Summarize failures
pylon-agent schedule add "Release owner" @weekly -- Prepare the weekly summary
pylon-agent schedule list --json
pylon-agent schedule list --all "Release owner" --json
pylon-agent schedule pause "Release owner" JOB_ID
pylon-agent schedule resume "Release owner" JOB_ID
pylon-agent schedule cancel JOB_ID --json
```

Use `--` between the expression and prompt to preserve literal flags such as `--json` and `--help`. One-shot expressions accept `in` and `at` with a future ISO timestamp. Interval expressions accept `every` or `each` with a minimum of 10 seconds. Seconds, minutes, hours and days accept compact and spelled-out units. Pylon also retains short one-shots such as `in 5s`. Cron uses five UTC fields with an optional `cron` keyword. The aliases are `@hourly`, `@daily`, `@weekly` and `@monthly`.

The global list spans the local daemon and requires no attached conversation. It includes scheduled, running and paused jobs. `-a` or `--all` includes completed, failed and cancelled jobs. JSON returns `{jobs: [...]}` ordered by the next run, with undated rows last. Each job carries the owner session ID, title, workspace, job ID, status, cadence, prompt, next run, most recent run and run count. Old jobs begin with zero recorded runs because earlier files stored no run history.

Cancel uses the existing full job ID. If two owners share an ID, the command fails without changing either. Retry with `schedule cancel AGENT JOB_ID`. Cancelled jobs retain their history, have no next run and cannot resume. The older low-level `schedule.remove` still deletes an entry. Jobs are persisted in each root's `long-tasks.json`. A turn interrupted by daemon shutdown is paused on restart for inspection.

## Protocol

- `session.list` accepts `view="active"` or `"catalog"` and `scope="workspace"` or `"all"`. The ordinary browser and manager views are unchanged.
- `workspace.selected.schedule_catalog` advertises detached schedule support. `schedule.list` accepts optional `session_id` and `include_inactive` and returns `schedule.list_result`. `schedule.cancel` accepts `id` and optional `session_id` and returns `schedule.cancelled` with `job`. Neither changes the client's attachment.
- `schedule.add` still uses the selected root and correlated `long_tasks.result`. The native CLI's JSON includes the new `job` alongside the original state. Older daemons can serve scoped operations through the prior task commands. Global operations require a daemon with catalog support.

Reference behavior follows Prime Agent `35ca7fa`, in `crates/pa-cli/src/daemon_command.rs`, `crates/pa-core/src/cron/mod.rs`, `crates/pa-daemon/src/scheduled_jobs/arms.rs` and `crates/pa-daemon/src/scheduling_catalog.rs`. Pylon keeps its workspace-aware session selection, existing job IDs and UTC cron implementation.
