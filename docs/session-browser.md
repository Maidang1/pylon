# Session browser

Press Left at an empty prompt or run `/sessions` to browse the current workspace. The list keeps the current chat attached while you search, watch another session, or queue a reply. Open a row to switch chats.

| Default key | Action | In the browser |
| --- | --- | --- |
| ↑ / ↓, Page Up / Page Down, Home / End | `tui.select.*` | Move between selectable rows. |
| Enter / → | `tui.select.confirm`, `app.agents.open` | Attach to the selected session, or toggle a subagent summary. |
| Alt+→ | `app.agents.expand` | Expand or collapse just the selected parent. |
| ← | `app.agents.back` | Move to a parent, collapse the root, or leave the browser. |
| Ctrl+G | `app.agents.searchContent` | Keep the query and switch between session metadata and message text. |
| Ctrl+W | `app.agents.watch` | Watch without attaching. Scroll up to pause following and press End to follow again. |
| Space | `app.agents.reply` | Compose a follow-up. Enter sends it and Esc cancels. |
| Ctrl+O | `app.agents.program` | View recorded Python steps that launch subagents. Esc returns to the selection. |
| Ctrl+F | `app.agents.factory` | Show the selected root's Factory runs. Repeat to switch to all workspace runs. |
| Ctrl+R / Ctrl+N | `app.agents.rename`, `app.agents.new` | Rename a root or start a new chat. |
| Ctrl+X / Ctrl+A | `app.agents.delete`, `app.agents.archive` | Ask to archive a root. Only **y** confirms. No permanent deletion or task cancellation. |
| Ctrl+L | `app.agents.archived` | Switch between active and archived lists. Ctrl+A restores an archived root. |

Type to search titles, first prompts, IDs and the workspace path. Spaces separate terms. In message mode the whole query matches a substring in a user message or completed assistant response. Matching ignores ASCII letter case. Child matches keep their ancestors visible. While you type a query, Space inserts a space. Move with the arrow keys or click a result to use Space for replies. Ctrl+W watches a matching session. Esc clears a query before closing the browser.

Message search scans the local journals listed by the workspace manager in the background. It includes saved history across branches and skips reasoning, tool output and private model context. Watch shows recorded messages, Python steps and errors, refreshing as new entries settle. These views require access to the daemon's local session directory and artifact home. They leave saved sessions inactive. Program view uses the parent's recorded Python steps and can show several calls. Pylon does not record a per-child source location.

A root reply uses the session inbox. Replies to children, including nested children, go through the scheduler of their original parent. A completed child can resume its earlier conversation. Sending to a saved child first loads its owner and restores each delegation in order. A queued receipt indicates acceptance for delivery. Failed and killed tasks reject queued follow-ups.

In the Factory filter, a child uses its root session. A run also matches its driver. Enter opens the run graph, → opens the driver, and Esc returns to the session list. Runs started without an owning chat are available in workspace scope.

Configure the actions in `$PYLON_HOME/keybindings.json` or `.pylon/keybindings.json`. The browser hints and `/hotkeys` reflect overrides.

## Reference

Prime Agent `35ca7fa` defines these interactions in `crates/pa-tui/src/keybindings/definitions.rs`, `agents_view/data_input.rs`, `agents_view/open_incident.rs`, `agents_view/reply.rs` and `agents_view/content_search.rs`. Its message filter is in `crates/pa-daemon/src/session_content_search.rs`. Pylon adds a separate read-only watch shortcut, child follow-ups and a recoverable archive confirmation.
