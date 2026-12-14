# Continue a saved conversation

Use a Prime Agent JSONL file, a Pylon session journal, a Pylon JSONL archive (v1 or v2), or a Markdown transcript. The source file stays untouched.

| Command | Result |
| --- | --- |
| `pylon-agent --resume` | Open the session browser. Use `--continue` to reopen the latest session directly. |
| `pylon-agent --resume ID` | Attach to an existing Pylon session. |
| `pylon-agent --resume ./chat.jsonl` | Continue the file in its saved workspace. |
| `pylon-agent --cwd . --resume ./chat.jsonl` | Use the selected workspace, including when the original directory is gone. |
| `pylon-agent --fork ./chat.jsonl` or `pylon-agent --fork ID` | Start a fresh copy in the current workspace and open the TUI. |
| `pylon-agent session import ./chat.jsonl` | Create a new local session and print its ID. |
| `pylon-agent session import ./chat.jsonl --all-branches` | Keep the Prime conversation tree in one new session. Print its ID. |
| `/resume 'saved chat.jsonl'` | Continue a managed copy in the attached workspace. Later resumes reopen that copy. |
| `/import 'saved chat.jsonl'` | Import a new copy into the current TUI workspace and attach to it. |
| `/import --list-branches 'saved chat.jsonl'` | Preview leaves and labels. The active path is selected. Use ↑/↓ and Enter to import one path, or Esc to leave the file untouched. |
| `/import --branch ID 'saved chat.jsonl'` | Import the selected path directly into a fresh session. |
| `/import --all-branches 'saved chat.jsonl'` | Import all Prime branches together and attach at the saved position. |
| `pylon-agent session fork ID --turn 7` | Copy the history before turn 7. Turn selection requires a Pylon session ID. |

For headless use, run `pylon-agent --resume ./chat.jsonl -p "Continue the review"` or `pylon-agent exec --fork ID "Try another approach"`. Quote paths containing spaces. The CLI recognizes paths with a slash or a `.jsonl`, `.md` or `.markdown` suffix. IDs refer to Pylon sessions. To open a Prime session, give its file path.

An original journal in this Pylon home's sessions directory reopens by ID. For an external file, the first resume creates a managed copy. Later resumes use that copy, including its new turns, keyed by the canonical file and workspace paths. Keep the source file available. Changes made in another program do not sync to the managed copy. Use import or fork to read a new copy. The original file's ID never replaces an unrelated local session.

## Continue a Prime tree

For Prime v2 or v3 JSONL, use `--all-branches` to keep the branches together. From the TUI, run `/import --all-branches 'chat.jsonl'`, then open [`/tree`](tree-browser.md). From a shell, run

```sh
id=$(pylon-agent session import ./chat.jsonl --all-branches)
pylon-agent --resume "$id"
```

The last source entry's parent chain determines the active path, even when the file ends with a label targeting another branch. Only that path replays and supplies model history. The other branches and their labels remain available after restart. Use Ctrl+D to see answers in the tree. Select a turn with Enter or use [`/tree --switch TURN_ID`](branch-switching.md) with the **local** turn ID. Use `/tree --edit TURN_ID` to recover the prompt as a draft.

Pylon shares completed turns. If two answers diverge within a turn, each gets a separate copy of that turn's prompt and any shared output, with the corresponding labels. This gives each answer a switch target. Each path contains the prompt once. A path with no user prompt gets a switch target named `Prime · ID` and has no prompt to edit. A compaction retains messages only from its own ancestry.

The importer validates every branch before creating a copy. A branch with no mappable conversation fails with `UnmappablePrimeBranch`. Two tips differing only in omitted entries that would collapse onto the same destination fail with `IndistinguishablePrimeBranches`. An invalid retained-message reference fails with `InvalidCompaction`. To recover an individual path, preview the file and import its entry ID. The original stays intact.

## Choose a Prime branch

For a Prime v2 or v3 JSONL file, list the branches before importing. The CLI reads the file locally without connecting to a daemon, creating a session or calling a model.

```sh
pylon-agent session import ./chat.jsonl --list-branches
pylon-agent session import ./chat.jsonl --list-branches --json
pylon-agent session import ./chat.jsonl --branch a1b2c3d4
```

Replace `a1b2c3d4` with an ID from the list. The asterisk marks the default path. Each import creates an independent session and prints its Pylon ID. Use `pylon-agent --resume ID` to continue it. Import again with another branch ID to keep both copies.

The JSON list has a `branches` array. Each item has `id`, `active`, `preview` and `labels`. The preview uses recent user or assistant text or a summary. Labels include the source `target_id`, `label` and `timestamp`. A label change alone does not create another branch. A tip can be a metadata entry such as `session_info`. You can also pass any exact Prime entry ID to import through that point. Unknown IDs and paths without importable messages fail. Branch options are unavailable for linear Prime v1, Markdown and Pylon files.

Prime records a label with `type: "label"` and `targetId` anywhere in the file. The latest assignment wins. A missing, null or blank label clears it. Pylon copies labels on each imported path to the corresponding local tree entries, including user turns, replies, summaries and tool notices. The local label time is the import time. Entries with no corresponding local row, such as settings, keep their labels only in the source and branch listing. Labels stay out of model history and exported transcripts.

## Export a file offline

```sh
pylon-agent session export ./chat.jsonl
pylon-agent session export ./chat.jsonl ./review.html
pylon-agent session export ./chat.jsonl ./review.md
pylon-agent session export ./chat.jsonl ./portable.jsonl
```

File export reads the file directly without a daemon or model. The default output is `pylon-session-chat.html` for the example above. Markdown output uses `.md` or `.markdown`. JSONL output is a Pylon v2 archive. Other output names produce HTML. Existing destinations are never overwritten. `session export ID [output]` still asks the daemon to export a Pylon session.

## What is carried over

Prime v1 files are linear. For v2 and v3, the default import, file resume, fork and offline export follow a single `parentId` chain, defaulting to the last entry. Use `--branch ID` to select a path or `--all-branches` to keep the whole tree. Both modes import summaries and retained messages after compaction. Earlier messages remain visible in the transcript. A missing parent, duplicate entry ID or unsupported version fails the import. Exporting an imported session writes only its current path.

Tool calls, tool output and shell activity become text. Images and video become placeholders. Hidden thinking, provider state, Python variables, files, undo checkpoints and running jobs are not transferred. No recorded action is executed during import. A new prompt can send the imported conversation to your configured model. Review sensitive material before continuing.

Daemon clients can send `session.import` with `path` and `list_branches: true` to receive `session.import_branches` with `path` and `branches`. Send this request separately from selection or resume.

Send `session.import` with `{"path":"chat.jsonl","all_branches":true}` to attach to one fresh root containing all branches. An optional `title` overrides the saved title. Use `all_branches` separately from `list_branches`, `branch_id` and `resume`. Read `session.tree` for local turn IDs and active flags, then switch with `{"action":"switch","turn_id":12}` using a returned ID.

For [Prime RPC navigation](tree_rpc.md), send `{"type":"import_jsonl","inputPath":"chat.jsonl","allBranches":true}` to `pylon-agent rpc --prime --daemon` or reopen the imported ID with `--session "$id"`. Use `allBranches` separately from `listBranches` and `branchId`. Find a labeled final reply in `get_session_tree` and pass its local `entry.id` as `targetId` to `navigate_tree`. A user prompt opens for editing. The native tree switch uses the turn ID instead.

To open a session, send `session.import` with `path` and optional `resume`. New copies also accept `title` and `branch_id`. Combining `branch_id` with `resume: true` fails with `BranchOnlyForCopy`. A client can use `session.fork` with `source_session_id` to copy into the selected workspace without attaching to the source first. Both attach to the result and return a `session.snapshot`. CLI launch options follow the final session attachment.

Prime Agent reference at `35ca7fa` under `crates/` includes `pa-cli/src/interactive_mode.rs`, `pa-cli/src/print_runtime.rs`, `pa-cli/src/session_export.rs`, `pa-core/src/export_html/mod.rs`, `pa-types/src/session.rs`, `pa-types/src/ai/mod.rs`, `pa-core/src/session/mod.rs`, `pa-core/src/session/tree.rs`, `pa-core/src/session/manager_ext.rs` and `pa-daemon/src/session_store/view.rs`. Pylon keeps its own archive format and write-once export behavior.
