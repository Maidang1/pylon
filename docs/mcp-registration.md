# Register MCP servers

`pylon-agent mcp add` writes a user entry under `mcpServers` in `$PYLON_HOME/config.json` (normally `~/.pylon/config.json`). Check it with `pylon-agent mcp get NAME`. The command redacts literal headers and environment values. Registration does not start a server or open a browser.

Use `/reload` in an open workspace to pick up changed definitions, then open `/mcp` to check status. You can also restart the daemon with `pylon-agent daemon restart`. Use `pylon-agent mcp --help` for all options.

## Start a local process in its own directory

```sh
pylon-agent mcp add reports --cwd "tools/report server" --env API_TOKEN=REPORTS_TOKEN -- python3 server.py --verbose
pylon-agent mcp get reports
```

The separator ends Pylon option parsing. Every following argument belongs to the server, including a second `--cwd`, `--help` or `--oauth`. The example stores this definition.

```json
{
  "type": "stdio",
  "command": "python3",
  "args": ["server.py", "--verbose"],
  "cwd": "tools/report server",
  "env": { "API_TOKEN": "${REPORTS_TOKEN}" }
}
```

The child starts in `tools/report server` under the **active workspace**. Registering from a different directory leaves that relative path intact. Use an absolute path for a single installation shared by all workspaces. Without `cwd` the child starts in the workspace, as before. The directory must exist at connection time. A missing directory fails the connection and appears in `/mcp`. The daemon does not change its own directory or the workspace advertised through MCP roots.

The optional global `pylon-agent --cwd DIR` selects a workspace. The `--cwd` following `mcp add NAME` configures only that server. The path is literal. Use an absolute path or shell-expanded `"$HOME/..."` for a home-relative location. The daemon resolves `--env CHILD=SOURCE` from its environment at connection time.

### Project trust

A project can also set `cwd` in `.mcp.json`. Project servers run outside the kernel sandbox and require approval. Check the displayed command and directory before allowing a server. The approval records the command, arguments and configured directory for this workspace and server name. Adding, removing or changing the directory requires a new approval. An older approval still applies to its unchanged command and arguments when both definitions omit `cwd`.

## Require OAuth on an HTTP server

```sh
pylon-agent mcp add issues --url https://issues.example.org/mcp --oauth
pylon-agent mcp login issues
pylon-agent mcp get issues
```

Replace the example URL with the server's MCP endpoint. Registration stores `"oauth": true`. Login uses the existing authorization flow with PKCE and a local callback. Use `--no-browser` to print the consent URL, or supply `--client-id`, `--port` and `--scopes` as required by the provider. The login helper requires Python 3 and HTTPS or loopback HTTP. It may probe the endpoint to discover authorization metadata.

After login, select the server in `/mcp` and press `r` to reconnect if it already tried to connect. With explicit OAuth, the daemon requires a usable grant for the exact server name and URL before sending MCP requests. A missing grant, a changed endpoint or logout prevents anonymous fallback. The credential cache handles refresh and a single retry on HTTP 401. If a connecting server is already exchanging a refresh token, another reconnect joins that attempt. This lets the daemon save a rotated token before the old connection disappears. You can still reconnect to replace a stalled HTTP handshake. Access and refresh tokens stay in the local `mcp-oauth` directory. Project entries cannot use user OAuth grants, even after approval.

To remove the local authorization while keeping the registration, run `pylon-agent mcp logout issues`.

- `--oauth` requires `--url` and conflicts with `--bearer-token-env-var` and an explicit `Authorization` header. Other headers still work. Use `--cwd` and `--env` only with stdio.
- Existing HTTP entries without an OAuth requirement keep their previous behavior, including support for `mcp login`, ordinary unauthenticated HTTP and configured headers.
- `--force` replaces the entire named definition. Successful add, replacement and removal clear any cached OAuth grant for that name. Login again after replacing an OAuth server. Rejected options and duplicate registrations leave the configuration and credentials untouched.

## Discover services in `/mcp`

Press `c` or `/` in the server list, including when the list is empty. Type to filter by name, alias, publisher, category or description. Multiple words narrow the results. Use ↑/↓ or Page Up/Page Down, then Enter. Esc returns to the server list.

- **Registered servers** show their live daemon status and tool count. Enter selects the registration in the server list. The actual registration wins when a catalog entry uses the same ID.
- **Requires setup** opens registration guidance. Check the provider's endpoint yourself before using `pylon-agent mcp add`, then run `/reload`. Catalog metadata never provides a login target, launches a process or starts an OAuth request.

The picker uses the [existing discovery catalog](mcp-discovery.md) with the built-in Linear, Notion and Slack descriptions and the optional `$PYLON_HOME/mcp-services.json` file. Reopen discovery to read edits. If the file is invalid, the picker reports that the catalog is unavailable and keeps registered servers accessible. Browsing the directory needs no network connection.

## Start OAuth from the terminal

1. Select an enabled, trusted user HTTP registration in `/mcp` and press `l` (lowercase L). Check the name and endpoint. Press **y** to begin or **n** or Esc to go back. Enter and pasted text cannot confirm. A user plugin alone cannot provide the required matching `config.json` entry.
2. Pylon runs its local `pylon-agent mcp login NAME --no-browser` command. This step contacts the configured server and authorization provider. Check the consent URL, press `c` to copy it if the terminal supports clipboard access, and open it in your browser. The TUI never opens the link automatically. Esc or Ctrl+C stops the local login process and callback listener. Cancelling locally cannot revoke a grant already issued by a provider.
3. After the browser callback, **Authorized** means the CLI saved a grant. Pylon rechecks the registration and requests a reconnect. Wait for **ready** to confirm the MCP handshake. Press `t` to review available tools. If a registration changed, check it and run `/reload` before retrying.

The TUI checks the complete configured URL, including its query, against the selected daemon registration before login and again before reconnecting. It rejects dynamic endpoints, disabled registrations and preset Authorization headers. The CLI performs resource and issuer checks, PKCE and callback state validation. Access and refresh tokens stay with the local CLI and daemon. Keep consent URLs private.

This flow requires the installed CLI, Python 3, HTTPS or loopback HTTP, a reachable browser and permission to listen on a loopback port. For providers requiring a preregistered client, fixed port or custom scopes, use the CLI options described above. The panel manages one local grant per server name.

## Connect with a bearer token in `/mcp`

Register the HTTP server first. For example, use `pylon-agent mcp add issues --url https://issues.example.org/mcp` with your actual endpoint. Run `/reload` if the workspace was already open.

1. Open `/mcp` and select the server with ↑ or ↓. Check the name, source and endpoint. Press `p` to add or replace a token. On an eligible failed connection, Enter also opens the token field. Use `t` to inspect tools.
2. Wait for **Paste token for NAME**. Type or paste the token alone, without a `Bearer ` prefix. The field shows a fixed mask. Backspace deletes a character, Ctrl+U clears the field, and Esc or Ctrl+C cancels. Never put a token in a slash command or shell argument.
3. Press Enter to save and verify. This replaces any previous token **or OAuth grant** for this name in the local user store. The daemon reconnects to the configured server and requests its tools. **Connected** confirms verification. **Token saved · verification pending** means the credential was stored but the handshake did not succeed. Check the reason, then press `r` to retry or `p` to replace the token. A credential change during verification is reported separately.

The field accepts one printable ASCII token. The TUI sends it directly over the local daemon socket, outside the prompt, history, model context and command line. A pending question or approval waits until the field closes. A disconnect or session change clears unfinished input. Press Esc to dismiss the cancellation message. The list and credential dialog omit URL queries and fragments. The daemon binds the credential to the exact URL, including its query.

Token entry requires an enabled, trusted **user** HTTP server with a fixed HTTPS or loopback HTTP endpoint. The daemon rejects an existing configured `Authorization` header. Use `e` to enable a disabled registration first. Project entries, even after trust approval, ACP connections and stdio processes cannot manage user credentials here. Use `l` for browser OAuth.

### Remove the local credential

Select a trusted user HTTP server, including a disabled one. Press `d` or Delete, check the server name and press **y** to confirm. Enter and pasted text do not confirm. Press `n` or Esc to cancel. Removal clears the shared local token or OAuth grant for that name across workspaces. It keeps the server registration and does not revoke a token at the provider. An enabled server can reconnect without credentials if it allows anonymous access. The TUI distinguishes a removal from an already empty store.

## Protocol and references

`mcp.state.servers[]` exposes the optional `cwd` and `oauth` fields. Project `mcp.trust_request` includes the configured `cwd` when present. The existing `mcp.trust`, `workspace.reload` and `mcp.reconnect` commands apply.

The TUI and Prime-compatible RPC share the same native commands. `mcp.set_static_token` replies with `mcp.token_result` and `mcp.remove_connection` replies with `mcp.removed`. The panel refreshes with `mcp.list` after a reply. The TUI rechecks the selected name and full URL against the latest roster before submitting. The native commands identify the target by name, so the daemon resolves the registration at execution time.

Prime Agent at `35ca7fa` routes selection in `crates/pa-tui/src/mcp_view.rs`, presents service status and setup guidance in `crates/pa-tui/src/mcp_view/rows.rs`, and handles login and masked paste in `crates/pa-cli/src/mcp_login.rs`. Pylon keeps explicit login confirmation and a local, read-only service catalog. It does not provision remote catalog accounts or offer a multi-account picker.

Prime Agent at `35ca7fa` defines the registration flags, credential replacement and persisted fields in `crates/pa-cli/src/mcp_command.rs` and the usage text in `crates/pa-cli/src/command_registry.rs`. Its `prime-agent-runtime/src/rlm/mcp.py` passes `cwd` to the stdio process and requires endpoint-bound credentials for OAuth. The matching login path lives in `crates/pa-core/src/mcp/login.rs`. Pylon keeps its own environment references, project trust rules and user credential store.
