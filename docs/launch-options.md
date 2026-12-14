# Configure one launch

```sh
pylon-agent --provider responses --model local-model --thinking high
pylon-agent --no-session --no-context-files exec "Explain the current diff"
pylon-agent prompt --model local-model --skill ./review/SKILL.md --json
pylon-agent --session-dir ./sessions --theme ./dark.json
pylon-agent -- --literal-message
```

The launcher sends overrides to the daemon on workspace selection, including an already running daemon. Children use their root's current profile. A later ordinary attachment to an idle session returns to saved settings. Settings for a live root are shared by clients of that root. The launcher leaves provider configuration and session headers unchanged.

- `--provider` accepts `responses`, `anthropic`, [`chat_completions`](chat-completions.md), [`google`](gemini.md), [`bedrock`](bedrock.md) or a [configured profile ID](provider-login.md). `--model`, `--api-key` and `--thinking` apply to this launch. Command-line keys can be visible in process listings or shell history. Prefer a saved profile when possible.
- `--system-prompt TEXT` changes the base instruction. Repeat `--append-system-prompt TEXT` to add guidance in order. Inspect the result with `prompt --json`.
- `--skill PATH` and `--prompt-template PATH` add explicit Markdown resources. They also work alongside `--no-skills` (`-ns`) and `--no-prompt-templates` (`-np`), which suppress automatic discovery for that kind. `--no-context-files` (`-nc`) skips project instruction files.
- Repeat `--theme NAME|FILE.json` to load terminal palettes. The last selection is active. `--no-themes` skips discovery. Use `/theme` to switch or `/reload` to reread files. See [keyboard and theme settings](terminal-bindings.md).
- `--session-dir DIR` uses an independent daemon socket and history directory while retaining the user configuration. `--no-session` uses a temporary daemon for interactive or one-shot work. Choose one of these flags. Workspace edits still affect real files.
- `--offline` suppresses online model discovery. It does not disable deliberate model calls or shell networking. `--verbose` reports the selected workspace, socket and session mode on stderr.
- `--mode` accepts `text`, `json`, `rpc`, `acp`, `a2a` and `daemon`. Use [A2A](a2a.md) for HTTP tasks and [autonomous checks](autonomous.md) to require verification before finishing a prompt.

`pylon-agent help` lists commands. Use `pylon-agent help factory graph` or `pylon-agent --help factory graph` to narrow the list without starting a conversation.

## Model-specific instructions

Create `$PYLON_HOME/model-prompts.toml` and place the referenced Markdown files under the same home directory. An example for the Responses provider follows.

```toml
[[rule]]
match = ["responses/my-model-*", "another-model"]
files = ["guides/tool-use.md", "guides/tests.md"]
```

Built-in guidance for `glm-5.3*` and `gemini-4-neon*` comes first. To replace the matching instructions, put `bash-over-subprocess.md` or `neon-async-v2.md` in `PYLON_HOME`. This also works without a user rule map.

Match patterns are case-insensitive. Each slash-delimited segment matches separately against the end of the provider/model selector. A trailing thinking level is ignored. Matching files are appended once in rule order. Paths must be relative and stay under the agent home. Pylon validates the whole map, including files on unmatched rules. A parse or file error disables the entire model-specific layer, including built-in additions, and returns a diagnostic. The base and workspace instructions remain available.

Run `pylon-agent prompt --model my-model-1 --json` to see the assembled `prompt` (also returned as `text`), `segments` and `diagnostics`. Each row includes a name, source, static or dynamic kind and Unicode character count. `cachedPrefixLen` is the byte length of the static part. Switching the model or provider replaces the frozen prefix at the next model step. Use `/context` to check provider-reported cache usage.

During an active context window, `/system-prompt` reflects the frozen instructions and current editable harness notes. Permission, skill, agent and MCP changes can be sent as separate updates. Start a fresh session or compact to rebuild the frozen window.
