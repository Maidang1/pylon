# Editing and stashing a prompt

Use these shortcuts in the native TUI's main input. The side conversation, approval dialog and other panels keep their own keys.

| Default | Binding | Action |
| --- | --- | --- |
| Ctrl+S | `app.prompt.stash` | Set the current draft aside. Press again with an empty input to restore it. |
| Ctrl+G | `app.editor.external` | Open the current draft in your terminal or graphical editor. |

## Ask a quick question without losing a draft

1. Write part of a prompt and press **Ctrl+S**. The input clears and Pylon shows `Stashed prompt`.
2. Type the shorter message and press **Enter**. While the main agent is busy, use Enter to steer it or **Alt+Enter** to queue a follow-up.
3. When the daemon accepts the message, the original draft returns to the empty input. Continue editing it and press Enter when ready.

If you already started typing, Pylon leaves that text alone. Finish or clear it and press Ctrl+S to restore the saved draft. A refusal leaves the stash available. A delayed acknowledgement cannot restore a stash you replaced after sending. A second Ctrl+S with another draft in the input keeps both drafts and tells you the stash is occupied.

The stash includes folded text, images, video and shell mode. An attachment by itself counts as a draft. If you are browsing a queued message with **Alt+Up** or **Alt+Down**, Ctrl+S leaves the preview and acts on your original draft. The queued message stays unchanged.

Each session has its own stash. Switching sessions also parks the current input separately, so returning to a session restores the unfinished input and leaves the manual stash available. Both live in the current TUI process and disappear when you detach. Stashing sends no prompt to the daemon or model.

## Choose an external editor

Set `VISUAL` or `EDITOR` in the shell that launches Pylon. A nonempty `VISUAL` takes precedence. For a graphical editor use its wait option so Pylon reads the file after you finish editing.

```sh
VISUAL="code --wait" pylon-agent
EDITOR=vi pylon-agent
```

Pylon splits the command on whitespace and appends the temporary Markdown file as the last argument. Shell expansion, quoting and pipelines are unavailable. For paths with spaces or more complex options, set the variable to an executable wrapper on your PATH.

**Ctrl+G** gives the terminal to the editor. The temporary file starts with expanded pasted text and the current input, including indentation. Image and video data stay in the TUI. Pylon creates the file exclusively with owner-only permissions under `$TMPDIR` or `/tmp` and removes it after the editor exits. The editor may keep its own backups or history.

Save and exit successfully to replace the text in the input. Pylon removes one final newline and keeps media attachments. Review the result and press Enter to send it. When editing a queued row, the queue's normal confirmation keys still apply. A missing editor, a failed launch, a nonzero exit or a read error leaves the original draft in place.

## Completion and remapping

Type `/model` and press **Enter** once to open the model picker. **Tab** keeps `/model ` ready for a model ID. A partial prefix such as `/mo` still completes to `/models `. The full `/models` command also works.

Open `/hotkeys` to check your active shortcuts. To change them, edit `$PYLON_HOME/keybindings.json` or the project's `.pylon/keybindings.json` and run `/reload`.

```json
{
  "app.prompt.stash": "alt+s",
  "app.editor.external": "ctrl+y"
}
```

The legacy `externalEditor` key also works. See [Terminal shortcuts and live reload](terminal-bindings.md) for binding precedence.

## Upstream reference

Prime Agent revision `35ca7fa` defines the shortcuts in `crates/pa-tui/src/keybindings/definitions.rs`. The session behavior comes from `prompt_stash.rs`, `session_ui/keys.rs` and `session_ui/prompt.rs`. The external editor handoff follows `external_editor.rs`, `interactive/run.rs` and `session_ui.rs` in the same source directory. Pylon uses its existing `turn.accepted` and `prompt.received` replies for restoration.
