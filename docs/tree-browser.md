# Browse and label conversation history

Open `/tree` in a saved root session. The initial view shows user turns. Press Ctrl+D to include assistant answers, tool results, errors and summaries. Press Ctrl+A to include recorded session settings and usage. Each row shows its entry ID. The header shows the turn used for switching, editing and copying. A filled circle marks the current visible point, a dot marks its ancestors and an open circle marks another branch.

## Keys

| Default | Action | Keybinding |
| --- | --- | --- |
| Shift+L | Edit the selected entry's label. Enter saves, an empty value clears, Esc discards. | `app.tree.editLabel` |
| Shift+T | Show or hide the label's last edit time in UTC. | `app.tree.toggleLabelTimestamp` |
| Ctrl+Left or Alt+Left | Fold a root or a branch with siblings. Otherwise jump up to a branch start. | `app.tree.foldOrUp` |
| Ctrl+Right or Alt+Right | Expand or follow the current branch to the next fork or leaf. | `app.tree.unfoldOrDown` |
| Ctrl+D | Default view | `app.tree.filter.default` |
| Ctrl+T | Hide tool results and settings | `app.tree.filter.noTools` |
| Ctrl+U | User turns only | `app.tree.filter.userOnly` |
| Ctrl+L | Labeled entries only | `app.tree.filter.labeledOnly` |
| Ctrl+A | All browsable entries | `app.tree.filter.all` |
| Ctrl+O or Ctrl+Shift+O | Cycle forward or backward in the order above | `app.tree.filter.cycleForward`, `app.tree.filter.cycleBackward` |

Use ↑/↓ to wrap through rows, Home/End to jump and PageUp/PageDown or ←/→ to page. Repeat a non-default filter key to return to the default view. Changing the filter or search expands folded rows. The picker keeps the selected entry when possible, then tries its closest visible ancestor and finally the last visible row.

Type or paste to search the displayed previews, entry kinds and labels. All space-separated terms must match. ASCII matching ignores case. Start with `/` to search for a word beginning with the reserved shortcuts `e`, `c` or `s`. Backspace removes one character. Esc clears a search before closing the picker.

Enter on a different turn offers **No summary**, **Summarize** and **Summarize with custom prompt**. The last choice accepts a focus for the summary. Esc goes back one step. The existing `s` shortcut explicitly enables a summary for the next switch, edit (`e`) or copy (`c`). Summaries may incur a model charge. Browsing and labeling make no model request. See [Switch conversation branches](branch-switching.md) for cancellation, command arguments and the effects of moving.

## Defaults

The TUI reads `$PYLON_HOME/settings.json` and then `.pylon/settings.json` in the workspace when opening the picker. A project value overrides the corresponding user value. For example, to show every browsable entry and skip the summary prompt on ordinary Enter, use the following settings.

```json
{
  "treeFilterMode": "all",
  "branchSummary": { "skipPrompt": true }
}
```

Valid initial filters are `default`, `no-tools`, `user-only`, `labeled-only` and `all`. Missing or invalid modes fall back to `user-only`. Skipping the prompt leaves summarization off. Rebind keys in the user or project `keybindings.json`. Some terminals send the same sequence for Ctrl+Shift+O and Ctrl+O.

## Protocol and storage

Send `session.tree` with `{}` to read the tree. The `session.tree_result` payload retains `turns` and `current_turn_id`. Each item in `entries` has `id`, `parent_id`, `turn_id`, `kind`, `text`, `active`, `label` and `label_ts_ms`. Parent links skip internal journal records. Text previews use up to 400 UTF-8 bytes. User turns use their recorded short preview. An entry without an associated turn can be labeled but cannot be a navigation target.

Send the following payload with `session.tree` to label entry 25.

```json
{"set_label":{"entry_id":25,"label":"Before parser rewrite"}}
```

Use a null or blank label to remove it. An acknowledged edit returns the refreshed tree and `label_entry_id`. An unknown target, multiline label or request combining an edit with navigation returns an error. Labels live in `$PYLON_HOME/session-artifacts/<session_id>/tree-labels.json`. They survive restart and stay local to the session. They are excluded from the model context, independent copies and journal exports. A second client sees changes when it reopens the tree.

The reference is Prime Agent `35ca7fa`, including `pa-tui/src/tree_selector.rs`, `tree_list.rs`, `keybindings/definitions.rs`, `pa-cli/src/interactive_mode.rs` and `pa-core/src/settings/manager.rs`. Pylon uses its own journal IDs and keeps complete tool calls and results together when navigating. Label changes leave the journal, active branch, redo history, Python state and workspace files untouched.
