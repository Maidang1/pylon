# Prime daemon resource and saved session RPC

Run `pylon-agent rpc --prime --daemon` and send one JSON object per line. These six read operations use the session selected by the [Prime daemon bridge](rpc-compatibility.md). An explicit `activeSessionId` must pass the same selection check as other daemon commands. The reference is Prime commit `35ca7fa`.

```jsonl
{"id":"resources","type":"get_resource_snapshot"}
{"id":"prompt","type":"get_system_prompt"}
{"id":"tool","type":"get_tool_definition","name":"python_repl"}
{"id":"connections","type":"get_mcp_connections"}
{"id":"page","type":"list_saved_sessions","cwd":".","scope":"current","limit":20}
{"id":"matches","type":"search_session_content","query":"timeout"}
```

## Resource views

| Command | Response data and source |
| --- | --- |
| `get_resource_snapshot` | `skills.list` supplies valid, unshadowed, user-visible skills and prompts, including slash command templates. Rows carry `name`, `filePath`, `sourceInfo`, optional description and prompt argument hint, and an artifact reference for a nonempty path. `contextFiles` comes from instruction and rule headings in the context segment of `prompt.inspect`. |
| `get_system_prompt` | `systemPrompt` contains the selected session's assembled `prompt.inspect` text. If the MCP segment contains a raw transport failure, that segment is replaced with an omission notice. No model request runs. |
| `get_tool_definition` | `name` must be a string. The engine's PTC schema supplies `toolDefinition.name`, `description` and `parameters`. The label uses the tool name. Unknown names return successful empty data `{}`. Python SDK methods and individual MCP tools are outside the model tool list. |
| `get_mcp_connections` | `mcp.list` supplies trusted, enabled connections and matching service cards. Only ready servers are connected. Counts use the daemon's filtered `tools_count`. The bridge returns public metadata only, excluding raw URLs, headers, commands, logs, tokens and trust records. |

Pylon does not expose a separate context file manifest, a theme catalog, or structured public resource diagnostics. The context file list depends on the rendered headings. Artifact IDs follow Prime's SHA-256 convention. Artifact retrieval is outside these commands. `themes` and the three `diagnostics` arrays are empty. MCP service suggestions, credential management, login actions and safe catalog diagnostics are unavailable through `mcp.list`. `credentials` and `catalogDiagnostics` are empty. `authKind` reports subscription for OAuth and the transport otherwise. The bridge never opens credential stores. Treat the prompt and session previews as private user content, including text users put in project instructions or messages.

## Saved sessions

`list_saved_sessions` takes `cwd` or `activeSessionId`. The active form uses the selected session's workspace and directory. The cwd form and search accept `sessionDir` only when it resolves to the daemon's session directory. Select a different store at launch with `--session-dir`.

The native `session.list` catalog supplies non-archived root journals in descending update order. `scope: "current"` restricts results to the requested cwd within the attached workspace. The default and `"all"` use the daemon's all-workspace catalog. A nonnegative `limit` bounds the walk, with zero treated as one. Each row streams as `session_list_item` with `session`, followed by `session_list_progress` with `loaded` and `total`. A nonempty walk ends with a completion progress frame. The final response contains `sessions`, `remaining` and, when more rows exist, `nextCursor`. Pass it back unchanged as `cursor`. The cursor resumes after a session ID in the live catalog. Updates can reorder pages because Pylon has no frozen scan snapshot.

Rows include journal path, ID, cwd, root depth, UTC creation and modification times, first prompt preview, native status and an optional title. Local `messageCount` counts user messages, completed assistant texts and Python results in the trace. Other workspaces expose metadata only. Prime's persisted model and thinking overrides, parent links, usage ledger, persistent shells and factory counts are unavailable from this catalog.

`search_session_content` requires a string `query` and returns only `sessionIds`. It trims whitespace, matches ASCII case-insensitively and preserves other UTF-8 text literally. A blank query matches nothing. Each eligible root is read through the workspace-checked `session.trace` service. Only `user.message` and `llm.text_done` text participate, including prior branches. Titles, reasoning, tool outputs and configuration are excluded. Full Unicode case folding and cross-workspace search are unavailable. Trace read errors, including the daemon's 64 MiB reply limit, fail the request.
