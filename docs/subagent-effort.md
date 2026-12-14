# Subagent effort

Choose how readily Pylon should delegate work when starting a session.

```sh
pylon-agent --subagent-effort low
pylon-agent exec --subagent-effort medium --jsonl "Review the CLI and daemon changes"
pylon-agent --subagent-effort high exec "Audit the session and kernel code"
```

The flag adds instructions to the model prompt. The model decides when to delegate. Pylon keeps the configured model, reasoning effort, permissions and scheduler settings.

| Level | Guidance |
| --- | --- |
| Omitted | Leave the existing prompt unchanged. |
| `off` | Work directly unless the user explicitly asks for subagents. |
| `low` | Delegate at most one or two isolated tasks that need substantial context. |
| `medium` | Run independent tasks in parallel. Handle a single lookup locally. |
| `high` | Split larger tasks early among two to four workers. Coordinate ownership, combine the results and verify the integrated work. |

Each child gets one level less than its parent. A `high` root gives its children `medium`, grandchildren `low`, and deeper descendants `off`. An unset preference stays unset throughout the tree.

## Depth and persistence

Use `/rlm-max-depth` to see the current chat's limit and source. The root is at depth 0. With the default limit of 2, a child can spawn a grandchild and the grandchild cannot delegate further. `/rlm-max-depth 0` blocks new spawns from this chat. Changes apply immediately, without interrupting or queuing a turn. An already frozen prompt can show the previous guidance until the next rebuild.

`/rlm-max-depth 12` saves an absolute depth limit for this chat. `/rlm-max-depth 12 --global` also writes `rlm_max_depth` to `$PYLON_HOME/config.json`. If that write fails, the TUI reports the error and the chat keeps its saved change. Other loaded chats keep their limits. Raising the limit leaves the scheduler's four parallel subagent slots and the `--subagent-effort` guidance unchanged.

Pylon resolves the first applicable source when creating or reopening a chat.

| Source | Value |
| --- | --- |
| `chat` | The last explicit setting in this chat's journal, including 0 or 2. |
| `inherited` | The parent's limit when the child was created. Older child journals without this field use the parent's limit at reopen. |
| `global` | The saved default for roots, including 0. |
| `env` | A positive decimal `RLM_MAX_DEPTH` from the daemon environment. Zero and invalid values are ignored. |
| `default` | 2. |

Prime Agent at `35ca7fa` parses a `u64` in `pa-tui/src/session_ui/settings.rs` and caps the effective child limit at `u32::MAX` in `pa-daemon/src/agent_engine/session_engine_impl.rs`. Pylon accepts decimal values from 0 through 4,294,967,295 and rejects larger command values before saving, so the displayed and enforced limits agree. The previous ceiling of 8 also affected journal recovery. Existing descendants can now reopen even after an ancestor lowers its limit. The numeric range describes the setting only. Each running worker still needs local resources.

The first JSONL event from `exec --jsonl` includes the session ID. Use it to inspect or continue the same session.

```sh
pylon-agent session status SESSION_ID --json
pylon-agent exec --session SESSION_ID "Check the combined diff"
pylon-agent resume SESSION_ID
```

Pass the flag only when creating a session. Combining it with a resume option is an error. A new session started with `/new` has no preference. The root journal header stores the selected level when the session first writes an entry. After a daemon restart, Pylon loads that level and derives each child's level from its depth. Ephemeral sessions disappear on exit. Independent forks and imported archives start without a preference.

RPC clients can send the same option in `session.create`.

```json
{"type":"session.create","payload":{"title":"Review","subagent_effort":"medium"}}
```

The optional `session.snapshot.payload.subagent_effort` field reports the level for that session, including a child's reduced level. Omit the field on creation to keep the original prompt. The preference never updates `config.json`. The separate `/refine` prompt has no delegation layer.
