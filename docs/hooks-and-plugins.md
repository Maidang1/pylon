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
pylon-agent plugin install ./my-plugin [--local] [--force]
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

In the TUI:
- `/plugins` lists installed plugins and component counts
- `/plugins enable <name> [user|project]` / `/plugins disable <name> [user|project]` toggles a plugin and reloads skills & MCP servers live
- `/reload` reloads workspace skills, hooks, plugins, and MCP servers

---

## Static Subagent Definitions

Markdown agent roles placed in `~/.pylon/agents/`, `~/.claude/agents/`, `<workspace>/.pylon/agents/`, `<workspace>/.claude/agents/`, or a plugin's `agents/` directory are indexed in the `## Subagents` section of the system prompt and can be launched via:

```python
res = await rlm.spawn("Audit auth.py", agent="auditor", background=False)
```
