# Terminal shortcuts and live reload

Open `/hotkeys` or `/help` to see the current shortcuts and their configuration names. Use Up, Down, Page Up, Page Down, Home and End to read the guide. Esc closes it. With an empty prompt, `?` opens the guide and Left opens the session browser. Left still moves the cursor when editing.

Pylon reads `$PYLON_HOME/keybindings.json` (normally `~/.pylon/keybindings.json`), then `.pylon/keybindings.json` in the workspace. A project setting replaces the user setting for that action. No file is required. To reuse Prime settings, copy selected entries into either Pylon file.

```json
{
  "app.session.resume": "ctrl+g",
  "app.agents.rename": "ctrl+y",
  "app.tools.expand": ["ctrl+o", "f4"],
  "app.hotkeys": "f2",
  "app.reload": "f5",
  "tui.input.newLine": ["shift+enter", "ctrl+j"],
  "tui.editor.cursorWordLeft": "alt+b",
  "app.thinking.toggle": []
}
```

Each value replaces all keys for one action. Use a string, an array of alternatives, or an empty array to disable a shortcut. Disabled actions disappear from the guide. Keep a working submit and cancel key. If you disable both, edit the file and restart the TUI. A terminal may encode some chords identically. For example, a line feed is Ctrl+J. Modifiers are `ctrl`, `alt`, `shift` and `super`. Order and case do not matter. Use `esc` or `escape`, `enter`, `tab`, `space`, arrows, `home`, `end`, `pageUp`, `pageDown`, `backspace`, `delete`, F1 through F35 or a single character.

## What changes

- `/reload` requests the normal workspace refresh. On a successful daemon reply the TUI rereads both files and rebuilds the theme list. No daemon restart or file watcher is needed. A deleted override falls back to the lower layer.
- `--theme FILE.json` reloads that file. Named themes are rediscovered. A selection made with `/theme NAME` stays selected by name. `--no-themes` continues to suppress discovery. An explicit file still works. If the active theme cannot load, the current colors remain in use.
- A malformed keybindings document leaves the previous keyboard configuration in place on reload. An invalid individual value is skipped. Unknown actions are ignored. The guide shows a diagnostic for conflicting explicit bindings. A new binding displaces the matching default in its scope. Two explicit claims in the same scope use the first action in the guide's definition order.
- Browser-specific shortcuts take priority in the browser. Selection shortcuts handle normal panels. The editor, search, and rename fields keep text input. Approval, trust, question and update decisions retain their fixed controls. A mapped shortcut invokes a built-in action only. No shell commands or macros are read from this file.

## Editing while work continues

Use [queue selection and follow-ups](queued-messages.md) to correct pending instructions. Use [draft stashing and the external editor](prompt-editor.md) to put aside the main prompt or edit it elsewhere. The shortcut guide shows the current bindings.

## Action names

The guide lists enabled actions. Additional actions with no default include `app.session.new`, `app.session.tree`, `app.session.fork`, `app.model.select`, `app.input.clear`, `app.reload`, `tui.viewport.top` and `tui.viewport.follow`. The session shortcuts invoke the same operations as `/new`, `/tree`, `/fork` and `/sessions`. Use a modifier to open the browser with a draft.

Pylon keeps Ctrl+C to detach, Ctrl+Z to suspend, Ctrl+B for background tasks, Ctrl+O for Python steps, Ctrl+T for thinking, Shift+Tab for permission mode, Ctrl+V for clipboard images, and Ctrl+P/N for history. `app.interrupt` defaults to Esc. `app.input.clear` interrupts an active response or clears an idle draft. The browser retains Ctrl+R to rename, Ctrl+N to create, Ctrl+A to archive or restore and Ctrl+L to switch lists. The corresponding actions are `app.agents.rename`, `app.agents.new`, `app.agents.archive` and `app.agents.archived`.

Prime Agent at `35ca7fa` defines replacements, scope conflicts and legacy aliases in `crates/pa-tui/src/keybindings.rs` and `keybindings/definitions.rs`. The effective guide and reload order come from `hotkeys.rs`, `session_ui/commands.rs` and `session_ui/settings.rs`. Pylon supports actions exposed by its own terminal. Legacy keys including `expandTools`, `resume`, `newLine`, `submit` and `selectCancel` work alongside qualified names. A qualified name wins within the same file. Pylon adds a project layer and never rewrites either file.
