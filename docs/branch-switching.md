# Switch conversation branches

Open `/tree` in a saved root session. The picker initially shows user turns, with the active path first. Use ↑ and ↓ to choose a turn. Enter on another turn opens a summary choice with **No summary** selected. Confirm with Enter or press Esc to return to the same row. See [Browse and label conversation history](tree-browser.md) for filters, labels and branch navigation.

| Key | Command | Result |
| --- | --- | --- |
| Enter | `/tree --switch 12` | Continue in this session after turn 12, including its reply. |
| e | `/tree --edit 12` | Move to just before turn 12 and load its original text into an empty editor. Nothing is submitted. |
| c | `/tree 12` | Open an independent copy through turn 12 with a fresh Python kernel. |
| | `/fork --turn 12` | Open an independent copy before turn 12. |
| s | Append `--summarize` to a command above | Toggle a summary for the next switch, edit or copy. The picker opens with this option off. |

For example, edit an earlier question, submit a different question, then open `/tree` and select the first answer's turn to return to it. Both paths remain available after a daemon restart. Editing uses the first recorded user message, including line breaks. It preserves a draft you have already started. Attachments are not recreated. A turn without a user message can be selected with Enter but cannot be edited.

## What moves

Switching changes the active conversation in every client attached to the session. The daemon keeps the same session ID, appends a journal item pointing to the destination, rebuilds model history along that path, then replays the transcript and snapshot. The marker tells the model that the live Python namespace, workspace files and external effects still reflect activity from other branches. No code or tools run again. Session-wide settings, usage and scheduled jobs stay with the session.

Wait for the current turn to finish or interrupt it first. Stop running subagents before moving. Use `/undo` or `/rewind` for checkpoint restoration. An actual move ends the previous redo chain. Selecting the current turn again leaves it intact. Undo on a revisited branch uses its recorded checkpoints when available. Pylon retains the newest 20 Python and 50 file checkpoints on the active path and the corresponding recent turns across the tree. Older branches can outlive their checkpoints.

## Carry a summary into the destination

By default, navigating or copying makes no model request. Press **s** in the tree picker, check that the summary is on, then press Enter, e or c. For a fork, use `/fork --turn 12 --summarize`. A summary can incur one additional model charge. The daemon shows the model before sending. Esc or `/tree --abort` interrupts the request. A provider may still bill work it has already performed.

| Command | Context added at the destination |
| --- | --- |
| `/tree --switch 12 --summarize` | A structured note about the branch being left, including constraints, decisions, progress, running work and next steps |
| `/tree --edit 12 --summarize failing tests` | The same sections with extra attention to failing tests, plus the original prompt in the editor |
| `/tree 12 --summarize --replace List unresolved questions` | A custom summary in the independent copy through turn 12 |
| `/fork --turn 12 --summarize` | A note in the new session about the work omitted by forking before turn 12 |

Pylon follows parent IDs from the old leaf back to the nearest ancestor shared with the destination. It excludes that ancestor, the common prefix and other branches. It selects recent text within the context budget, using a 16,384-token reserve on normal windows. Earlier summaries and compacted history can contribute. With no conversation to summarize, the move or copy proceeds without a model call. An in-place switch to the current turn is a no-op.

The helper uses the configured `auxiliaryModel` when allowed and large enough, otherwise the session model. The request disables tools and retries. It asks for at most 2,048 output tokens in the prompt. The provider's normal generation limits still apply. A failed, cancelled or empty model response leaves the selected conversation unchanged. A completed request counts once toward the originating session's usage, including when the destination is a copy.

The note contains `<read-files>` and `<modified-files>` sections when evidence exists. Pylon builds them from successful `fs.read`, `fs.write`, `edit.create` and `edit.replace` host calls and earlier branch-summary details. Modified files take precedence over reads. Each sorted list holds up to 200 paths, with a combined 6,000-character budget that drops read-only paths first. This is a history of recorded SDK operations. Shell commands, direct Python I/O and potentially truncated paths in host-call previews are excluded. The summarizer does not inspect the current filesystem to infer changes.

## Daemon protocol

Send `session.tree` with one of these payloads.

| Payload | Response |
| --- | --- |
| `{}` | `session.tree_result` with turn IDs, parent IDs, labels, active flags and the current turn ID |
| `{"action":"switch","turn_id":12}` | `session.tree_switched` after the target turn |
| `{"action":"edit","turn_id":12}` | `session.tree_switched` before the target turn, with `editor_text` for the requesting client only |
| `{"turn_id":12}` | Legacy copy followed by attachment to the new session |
| `{"action":"switch","turn_id":12,"summarize":true,"custom_instructions":"Focus on tests"}` | In-place move with `summarized:true` if a note was generated |

`session.fork` accepts the same summary options with a `turn_id` and optional `title`. Omit `action`. Set `replace_instructions:true` with nonempty `custom_instructions` to replace the default sections. A focus alone cannot opt in to a paid call. Attach to the source session first when summarizing a fork. Summaries require a persistent, idle root session with no active subagents. Offline mode prevents a model request.

Send `session.branch_summary.abort {}` or `stream.interrupt {}` on the requesting connection while the model runs. Cancellation returns `session.tree_switched` with `changed:false` and `cancelled:true` for both moves and copies. A successful copy uses the regular attachment and snapshot flow. Each generated `branch_summary` journal entry includes the text, source session, old leaf, common ancestor, model, reported token counts and `details.readFiles` / `details.modifiedFiles`. It augments the selected history without erasing the shared prefix. Native JSONL export preserves the entry. Markdown includes the note as text.

A move republishes `session.attached`, the active timeline and `session.snapshot` using the original session ID. The reply reports `turn_id`, `changed`, `kernel_reset:false` and `files_restored:false`. `current_turn_id` is omitted at the root. Reselecting the current turn returns `changed:false` without writing or replaying history. Invalid targets return an error.

## Prime reference

Prime Agent at `35ca7fa` implements navigation and user-message editing in `crates/pa-daemon/src/branch_navigation.rs` and `crates/pa-tui/src/session_ui/sessions_fork.rs`. Its `crates/pa-daemon/tests/replacement_kernel_e2e.rs` checks that a tree move keeps the Python namespace warm. The summary selection and file-list rules follow `crates/pa-core/src/session_engine/branch_summarization.rs` and `compaction_utils.rs`. Prime attaches optional summarization to tree navigation. Pylon also offers it on explicit turn-based forks. Pylon labels individual entries and navigates complete turns under the existing idle-session rule.
