# Lifecycle Hooks, Plugins, and Subagent Definitions

Pylon implements Claude Code-compatible **Hooks** and **Plugins** (including **Marketplaces** and static **Subagent** definitions).

---

## Lifecycle Hooks

Hooks execute deterministic shell commands at fixed points in an agent session's lifecycle.

### Supported Events

| Event | When it fires | Can block? |
| --- | --- | --- |
| `SessionStart` | Once per process when a root session begins or resumes | No |
| `UserPromptSubmit` | After a user submits a prompt, before it is recorded or sent to the model | Yes |
| `PreToolUse` | Before `python_repl` or an SDK host tool (`sh.run`, `edit.replace`, `fs.write`, `mcp.call`, etc.) runs | Yes (and can rewrite `updatedInput`) |
| `PostToolUse` | After `python_repl` or an SDK host tool completes | No (exit code `2` or `additionalContext` feeds back to the model) |
| `Stop` | When a root turn finishes without tool calls (capped at 5 consecutive blocks) | Yes (forces a continuation step) |
| `SubagentStop` | When a spawned `rlm` child subagent finishes (capped at 3 consecutive blocks) | Yes (queues a continuation turn) |
| `Notification` | On `approval_prompt` (`permission_prompt` alias) or turn completion (`idle_prompt`) | No |
| `PreCompact` | Before automatic or manual `/compact` summarization | No (`additionalContext` is appended to compaction instructions) |

### Configuration Sources

Hooks are discovered in order from:
1. `~/.pylon/config.json` (`"hooks"` key) and `~/.pylon/hooks.json`
2. `~/.claude/settings.json` (`"hooks"` key, when `skills.claude_compat` is enabled)
3. Enabled user plugins (`hooks/hooks.json` or inline `"hooks"` in `plugin.json`)
4. `<workspace>/.pylon/settings.json` (`"hooks"` key)
5. `<workspace>/.claude/settings.json` and `<workspace>/.claude/settings.local.json` (`"hooks"` key, when `skills.claude_compat` is enabled)
6. Enabled project plugins (`hooks/hooks.json` or inline `"hooks"` in `plugin.json`)

Both Claude Code nested matcher groups and flat shorthand entries are supported:

```json
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Edit|Write",
        "hooks": [
          { "type": "command", "command": "python3 scripts/guard.py", "timeout": 30 }
        ]
      }
    ],
    "PostToolUse": [
      {
        "matcher": "Edit|Write",
        "command": "prettier --write ."
      }
    ]
  }
}
```

### Tool Matchers & Claude Code Aliases

Empty matchers and `"*"` match everything. Matchers support `|` alternation, `^`/`$` anchors, `\.`, and `.*` / `*` wildcards. Pylon matches both native tool names and Claude Code aliases:

- `sh.run`, `sh.bg` → `Bash`
- `edit.replace` → `Edit`
- `fs.write`, `edit.create` → `Write`
- `fs.read` → `Read`
- `search.glob` → `Glob`
- `search.rg` → `Grep`
- `rlm.spawn`, `rlm.gather` → `Agent`, `Task`
- `mcp.call` → `MCP`, `mcp__<server>__<tool>`

### Hook Protocol (stdin, env, exit codes, stdout JSON)

- **stdin**: JSON payload containing `hook_event_name`, `session_id`, `cwd`, and event-specific fields (`tool_name`, `tool_input`, `tool_response`, `prompt`, `stop_hook_active`, `last_assistant_message`, etc.), capped cleanly at 48 KiB.
- **Environment variables**: `PYLON_WORKSPACE`, `CLAUDE_PROJECT_DIR`, `PYLON_SESSION_ID`, `PYLON_HOOK_EVENT`, plus `PYLON_PLUGIN_ROOT` and `CLAUDE_PLUGIN_ROOT` for plugin hooks. Set `PYLON_DISABLE_HOOKS=1` to bypass all hooks.
- **Exit code `0`**: Allowed. Plain-text stdout is injected as `additionalContext`. If stdout is a JSON object, Pylon handles:
  - `continue: false` (`stopReason`) or `decision: "block" | "deny"` (`reason`)
  - `permissionDecision: "deny"` or `hookSpecificOutput.permissionDecision: "deny"` (`permissionDecisionReason`)
  - `updatedInput` or `hookSpecificOutput.updatedInput` (replaces tool arguments for `PreToolUse`)
  - `additionalContext`, `hookSpecificOutput.additionalContext`, `systemMessage`
- **Exit code `2`**: Blocks blocking events using stderr (or stdout) as the reason; on `PostToolUse`, feeds the message back to the model.

### CLI & TUI Commands

```sh
pylon-agent hooks list [--json]
pylon-agent hooks test PreToolUse --tool sh.run --input '{"cmd":"rm -rf /"}'
```

In the TUI, run `/hooks` to inspect active hooks and diagnostics.

---

## Plugins & Marketplaces

Plugins bundle **Skills**, **Commands**, **Prompts**, **Subagents**, **Hooks**, **MCP servers**, and **LSP configs** in a directory with `.claude-plugin/plugin.json` (or `.pylon-plugin/plugin.json`):

```text
my-plugin/
├── .claude-plugin/plugin.json
├── skills/<name>/SKILL.md
├── commands/<name>.md
├── prompts/<name>.md
├── agents/<name>.md
├── hooks/hooks.json
├── .mcp.json
└── .lsp.json
```

Strings inside plugin hooks, skills, agents, and `.mcp.json` expand `${CLAUDE_PLUGIN_ROOT}` and `${PYLON_PLUGIN_ROOT}` to the installed plugin root. Plugin skills/commands/agents can be invoked directly or namespaced as `<plugin>:<name>` (e.g., `/my-plugin:review` or `skills.invoke("my-plugin:review")`).

### CLI & TUI Management

```sh
pylon-agent plugin validate ./my-plugin
pylon-agent plugin install <directory|git-url|npm:spec> [--local] [--force]
pylon-agent plugin list [--local] [--json]
pylon-agent plugin enable <name> [--local]
pylon-agent plugin disable <name> [--local]
pylon-agent plugin update [name] [--local]
pylon-agent plugin remove <name> [--local]

pylon-agent plugin marketplace add <path-or-git-url-or-owner/repo>
pylon-agent plugin marketplace list [--json]
pylon-agent plugin marketplace update [name]
pylon-agent plugin marketplace remove <name>
pylon-agent plugin search [query] [--json]
pylon-agent plugin install <name>[@marketplace] [--local]
```

### Using the plugin picker

`/plugins [search]` and `/plugin [search]` open a combined picker. Type or paste to refine the search. Each word must match. Try a marketplace keyword plus the marketplace name, or a service alias plus a word from its description. Names and aliases rank ahead of description matches. The picker also accepts close ASCII abbreviations for service names.

Use **↑/↓** to select or **Page Up/Down** to move eight rows. **Tab** and **Shift+Tab** cycle through all results, installed plugins, available marketplace entries and MCP services. **Esc** closes the picker.

| Selected row | Action |
| --- | --- |
| Marketplace entry | **Enter** shows the plugin, marketplace, version, source and installation scope. **Tab** switches between user and project inside this confirmation. Installation enables the plugin. |
| Installed plugin | **Enter** toggles loading in the displayed scope. **Ctrl+U** reviews an update from the recorded directory, Git, npm or marketplace source. **Delete** removes that scope's installed copy and registry entry. |
| Registered MCP server | **Enter** toggles the server. **Ctrl+O** opens its live management view in `/mcp` for trust, credentials, tools and reconnect. |
| MCP suggestion | **Enter** shows registration guidance. Supply and verify your own endpoint using [MCP registration](mcp-registration.md). The picker never takes endpoints or credentials from a suggestion. |

Press **y** to confirm a change or **n** / **Esc** to cancel. Plugins may provide executable hooks, commands and MCP servers. Check the source before enabling a plugin. A Git marketplace entry can require network access after explicit install confirmation. **Ctrl+R** rereads the local registries and service catalog without downloading or updating packages. A matching installed copy replaces its marketplace result.

**Ctrl+A** opens a separate source field for direct installation. Enter a directory, a Git URL or `npm:package`. Press **Enter** to review the source, then **Tab** to choose user or project scope and **y** to install. Search text is never used as a source. Keep credentials out of this field. Git and npm can access the network after confirmation. The native CLI disables npm lifecycle scripts.

**Ctrl+G** opens the user marketplace registry, including empty marketplaces. It preserves the current search when you return with **Esc**.

| In the marketplace registry | Action |
| --- | --- |
| **Ctrl+A** | Enter a directory, Git URL or GitHub `owner/repo`. An existing directory takes precedence. Review the resolved source and confirm registration. This installs no plugins. |
| **Enter** | Search the combined picker by the selected marketplace name. |
| **Ctrl+U** | Review a fast-forward Git pull or revalidate a local marketplace. This leaves installed versions unchanged. |
| **Delete** | Confirm unregistering the marketplace. Pylon removes its managed Git checkout and keeps local source directories and installed plugins. |
| **Ctrl+R** | Reread local records without contacting the remote. |

A plugin update affects one installed copy and retains its enabled state. The catalog version is informational. Direct Git refs, explicit npm versions and Git marketplaces pinned to a ref are skipped on update. A marketplace entry with a Git ref uses that ref when checked out.

For local operations, the picker passes `--expect-local=<absolute-path>` to the CLI. For remote catalog installs, remote updates and registered marketplace changes it passes `--expect-source=<digest>`. The CLI checks the source again before fetching or removing a marketplace. If the URL, ref, subdirectory or registration changed after review, refresh and review again. These checks identify the source. Files, branch contents and unpinned package versions can still change at that source.

Use the CLI for forced replacement or bulk updates. `--local` selects project scope for plugins. Marketplace registrations belong to the user.

`/plugins list` prints an installed inventory. `/plugins enable <name> [user|project]` and `/plugins disable <name> [user|project]` change loading directly. `/reload` reloads workspace skills, hooks, plugins and MCP servers.

---

## Static Subagent Definitions

Markdown agent roles placed in `~/.pylon/agents/`, `~/.claude/agents/`, `<workspace>/.pylon/agents/`, `<workspace>/.claude/agents/`, or a plugin's `agents/` directory are indexed in the `## Subagents` section of the system prompt and can be launched via:

```python
res = await rlm.spawn("Audit auth.py", agent="auditor", background=False)
```
