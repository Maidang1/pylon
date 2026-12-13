# Improving a workflow from local traces

Run in the project, or put `--cwd /path/to/workspace` before `trace`.

```sh
pylon-agent trace improve
pylon-agent trace improve --json
pylon-agent trace --no-open
```

The first two commands read the current branch of each listed workspace session through the daemon without attaching. They do not invoke a model, replay commands or install skills. An unreadable session has its own error. The existing `trace scan` problem list and the viewer still expose local session content. Treat those as private.

Search the viewer by the 12-character session reference in the report. Expand **Workflow hints and checks** and choose a step number. For a regression the links lead to the earlier pass, compaction and later failure. Selecting another branch recomputes its evidence. The CLI only draws skill examples from current branches.

## What the report measures

The JSON response contains `sessions`, `skills`, `feedback` and, after successful installation, `installed`. Each session includes a hashed `sessionRef`, `hints`, `checks`, `delegations` and session-wide `children` counts. Each hint gives a rule, a journal `stepId`, an action and, where available, a `relatedStepId`, `compactionId` or `outputBytes`.

| Evidence | How to use it |
| --- | --- |
| Repeated successful `fs.read` path with no observed SDK edit to that path | Check the ranges and intervening changes. Keep the useful value in the REPL or request a narrower range. Summaries omit ranges and shell edits may change a file. |
| Identical recorded cell output of at least 1 KiB, or truncated output left unread | Filter at source. Byte counts describe duplicate recorded fields. They cannot establish token savings. |
| Matching turn labels, failed or interrupted turns, blocked goals, repeated failures and hidden SDK failures | Compare the earlier outcome and change the failing assumption. A label can be a shortened first line shared by different prompts. |
| Re-read after compaction, summary at least as large as its input, or the same check summary passing before compaction and failing later | Inspect the summary and intervening changes. Timing alone cannot establish causation. |
| Acceptance gate and attempts, recognized test, typecheck or lint invocation | Check the affected behavior and target. A successful exit alone cannot prove coverage. Manual checks are labeled separately. Unknown commands, compound commands and potentially truncated summaries do not certify a workflow. |
| Spawn, gather, collect, wait and message calls, recorded child counts | A returned call or finished child does not establish acceptance. Inspect [delegation verification](agent-delegation.md) and verify integrated changes. Root traces do not contain full child journals. |

## Review and install

A draft needs at least two completed turns with matching file category, observed operations and final check family. Examples can span sessions. Matching timestamped fork copies count once. A turn must contain a read, edit or child result call and a passing agent check after the relevant work, or a passing independent acceptance gate. Failed SDK calls, incomplete cells, skipped actions, manual execution, blocked goals and missing completion evidence disqualify a turn. The classifier uses an allowlist of command prefixes. Custom wrappers may need a recorded acceptance gate.

Read the complete `markdown` and verify the cited steps before installing. The draft lists up to five examples and the total count. It uses fixed vocabulary and journal references. It omits prompts, paths, raw commands, stdout, credentials, child names and session IDs. Session references are stable for local lookup and can be correlated across reports. Review the draft for project-specific applicability.

```sh
pylon-agent trace improve --install <review-id>
pylon-agent skills list
```

Replace the placeholder with the exact `reviewId` from the preview. The CLI recomputes candidates and matches the SHA-256 prefix of the rendered bytes. A changed draft needs a new review. Only a fresh directory under `<workspace>/.pylon/skills/<generated-name>/` can be created. The installer refuses symlink parents and existing skill directories and creates only `SKILL.md`. There is no overwrite option or generated script.

## Feed a finding back into Evals

Turn a repeated failure into a minimal non-sensitive fixture with an independent check. See [Evals](../evals/README.md) and use `bun evals/run.ts --list` to find a comparable task. Compare the same model and fixture before and after the change. Check verifier pass and false completion first, then repeated calls, usage and elapsed time. Evals runs in isolated workspaces. An installed project skill only participates if the fixture explicitly includes it and the task exercises it. The offline smoke checks runner integration. Live runs may incur charges.

## Focused verification

After building the native CLI, run `bun test tests/trace_improvements.test.ts`. The fixture uses a local Unix socket and temporary workspace. The two standalone checks run with `zig test zig/clients/trace/trace_improvements.zig` and `zig test zig/clients/trace/trace_skills.zig`.
