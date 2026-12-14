# Side questions with `/btw`

Use the native TUI to ask about the current work without steering or interrupting it. For example, while Pylon is preparing an edit, enter `/btw Why does this change need a migration?` or `/side Why does this change need a migration?`. A private panel opens above a separate editor. Type a follow-up directly, such as `Which callers would it affect?`.

Use **Enter** or **Alt+Enter** for the first question and for follow-ups. Both keys keep the question out of the main queue, even when you have selected a pending message for editing. In that case Pylon leaves the pending message untouched and restores the draft you had before browsing the queue. Type `/si` and press Tab to complete the alias.

The panel shows `Thinking…` until text arrives. It renders answers as Markdown and highlights your questions separately. Reasoning and tool arguments stay hidden. A model retry clears the previous preview. When the response completes, the final answer replaces the preview. If the request fails or you cancel it, any visible fragment is marked `Partial` and stays out of follow-up context.

## During an approval

At the list of approval choices, type or paste `/btw What would this command change?` and press Enter. Typing the first slash moves focus away from the approval shortcuts. You can also press **Ctrl+B** and type the question without a prefix. In the rejection feedback editor use **Ctrl+B** so that paths and slashes in your feedback remain editable.

If an approval arrives while you are typing a recognized `/btw` or `/side` command, the side editor takes over that draft. If the pane is already open, it shows `审批待处理`. Digits, approval shortcuts and Enter now belong to the side editor. Press **Esc** to discard the side conversation and return to the pending decision. The selection, preview and any rejection feedback are preserved. If another client resolved the request, Pylon shows the current main view.

| In the side panel | Result |
| --- | --- |
| Enter or Alt+Enter | Send the question or follow-up. If a request is running, the draft stays in place for you to send later. |
| Shift+Enter or Ctrl+J | Insert a line break. Multiline text pasted in the panel stays editable at the cursor. |
| ↑ / ↓ | Browse questions and Bash commands at the edges of the side draft. The main prompt has its own history. |
| PgUp / PgDn or mouse wheel | Scroll the private conversation. While you read earlier rows, streaming leaves your position alone. Return to the bottom to follow incoming text. |
| Ctrl+O or click the panel title or body | Expand the panel and show all retained Bash output. Repeat to return to the compact view with the last 20 wrapped rows of each command. |
| Ctrl+C | Cancel the current side answer, private Bash approval or running Bash process group. Earlier answers stay in the panel. When idle, clear the side draft. |
| `/btw cancel` | Cancel the current side request from the editor. During a Bash approval use Ctrl+C. |
| Esc or `/btw clear` | Close the pane, cancel any request and forget the thread. If text is selected, the first Esc drops the selection and the next closes the pane. |
| Ctrl+D | Detach the terminal when the side editor is empty. With text present, delete forward. |

The panel uses `tui.input.submit`, `app.message.followUp`, `app.clear`, `app.tools.expand` and the viewport bindings from `keybindings.json`. A custom `app.interrupt` cancels the private operation. Esc and a custom `app.input.clear` return to the main thread. Pylon keeps Ctrl+C local to this pane and leaves the main turn and approval alone.

The side panel accepts text. A path such as `/tmp/report` is ordinary text. Other built-in commands and skills are disabled here. Image drafts stay editable and are never submitted as a main prompt by `/btw`. Return to the main prompt to send attachments.

## Running Bash in the panel

Once the panel is open, type a command at the start of a new input. Both shortcuts run in the session workspace through `/bin/bash -c`. Neither starts a model turn.

| Input | What the next side question can see |
| --- | --- |
| `!git status --short` | The command and its output. Ask `Which files should I review first?` to use the result. |
| `!!git status --short` | Neither the command nor its output. Both remain visible in the panel and the command is available through ↑ until you close it. |
| `!` or `!!` alone | Nothing runs or reaches the model. |

The shortcut applies to input in the open panel. An initial `/btw !example` asks a text question. Recalling that question with ↑ keeps the `/btw` prefix so Enter still asks about the text. A model answer containing `!` can never trigger a command. A running question or command holds the panel until it settles. If you try to submit another request, the editor keeps the draft.

**Permissions apply to both shortcuts.** In `ask`, review the displayed command, working directory and sandbox status. Press **y** to allow this one run or **n** to reject it. Pasting a choice or pressing Enter cannot grant permission. The main approval remains pending, including any rejection feedback. The private decision grants no future permissions.

| Session mode | Execution |
| --- | --- |
| `plan` | Requires the read-only sandbox. Without it the daemon refuses the command. |
| `ask` | Requires a private confirmation. Uses the workspace sandbox when available. |
| `auto_edit`, `auto` | Uses the workspace sandbox when available. Unsandboxed runs require a private confirmation, keeping the command out of any model reviewer. |
| `full_access` | Runs directly without a sandbox or a new prompt. |

Changing modes while an approval is pending invalidates that decision. Configured `PreToolUse` hooks matching `sh.run` or `Bash` receive the command for both shortcuts. A blocking hook or an attempted rewrite stops execution. Hook context and output stay out of the main thread. Use `!!` to exclude a result from the model, keeping in mind that commands and configured hooks still have real effects on the machine. Closing the pane cannot undo writes.

The panel streams stdout and stderr together and shows the exit code. Live preview stops at 50 KiB. The final view retains the last 2,000 lines within 50 KiB and marks truncation. No full-output file is saved. A nonzero exit can still provide useful evidence for a follow-up with `!`. Rejections, launch failures, cancellations and the 120-second timeout never seed the conversation.

## Context, privacy and errors

Each question uses the effective session model, including a session model override, and follows the session retry setting. Pylon reads the assembled instructions shown by `/system-prompt`, including workspace rules, without changing the main prompt cache. It appends one `<side_question>` instruction to this private request. Messages retain their original text. Each request takes a fresh copy of the main conversation, then replays earlier successful side exchanges and completed `!` results in order.

The model can see quoted tool records, including the pending operation when it is in context. It has no tools and cannot grant an approval. A provider may charge for these calls. Private means isolated from the main agent, journal, session usage totals and other clients. The configured model provider still receives the context and question.

The daemon keeps one active request per connection. Switching sessions or disconnecting forgets this thread. A provider error, tool request, truncated response, progress-only message or empty answer stays in the pane as an error. Only complete answers enter the context for follow-ups. Cancellations, failed attempts and local notices stay out of that context. To act on a suggestion, close the pane and explicitly tell the main agent what to do.

## Client protocol and scope

Private replies carry `seq = 0`, the session ID and `payload.text`. All events go to the requesting connection. The client uses ordered clear acknowledgements to keep late replies out of a reopened pane.

| Command | Events |
| --- | --- |
| `consult.ask` with `{"text":"..."}` | Append `consult.delta` chunks, discard the preview on `consult.retry`, then replace it with `consult.answer`. |
| `consult.bash` with `{"command":"pwd","exclude_from_context":true}` | The flag defaults to false. If required, `consult.bash.approval` supplies a connection-local numeric `call_id`. Execution sends `consult.bash.start`, optional `consult.bash.delta` chunks and a final `consult.bash.end` with the retained output, `exit_code` and `truncated`. |
| `consult.bash.resolve` with `{"call_id":1,"allow":true}` | Only the owning connection can answer the pending request, once. Pass false to decline. A stale decision or rejection returns `consult.error`. |
| `consult.cancel` or `consult.clear` with `{}` | `consult.cancelled` or `consult.cleared`. Any failed request reports `consult.error`. |

The terminal relies on connection-local history. A client can instead pass `previous_turns` as an array of `{ "question": "...", "answer": "..." }` pairs on `consult.ask`. An explicit array, including an empty array, replaces private history for that request only. Its answer does not enter the terminal thread.

Pylon keeps a few deliberate differences from Prime. Its side instruction lives in the system prompt so existing client messages stay unchanged. Pylon omits tool definitions and rejects a tool request immediately. Only complete replies seed a follow-up, even when a cancelled answer had visible text. Expanding the panel leaves the main transcript's detail setting untouched. The extra `clear` and `cancel` commands and private Bash approvals remain available.

Prime Agent at `35ca7fa` defines the alias in `crates/pa-types/src/slash_commands.rs`, side input and cancellation in `crates/pa-tui/src/session_ui/{commands,prompt,keys}.rs`, and streaming in `crates/pa-core/src/session_engine/side_question.rs` and `crates/pa-daemon/src/side_question.rs`. The Bash behavior follows `crates/pa-tui/src/{bash_bang,side_question,session_ui/bash}.rs` and `crates/pa-daemon/src/user_bash.rs`. Pylon uses connection-local execution and approvals so the main turn can keep running and its approval stays separate.
