# MCP discovery in the Python REPL

Use `await mcp.list_connections()` to find the servers available to this workspace. Each row has a `connectionId`, a transport, a source, a status and the live registry state. A connected row means the server finished its MCP handshake and supplied a complete tool inventory. A server that is starting or failed has status `not_connected` with state `connecting` or `failed`. Disabled and untrusted servers are omitted from connections.

## Find and call a tool

```python
scope = await mcp.search_tools("issue")
print(scope["tools"], scope["searched"], scope["unavailable"], scope["truncated"])
```

A hit contains `connectionId`, `name` and `description`. Inspect the server's input schema before calling. For a connection called `work` that actually advertises `find_issues` with a string argument named `query`, use the following sequence.

```python
tools = await mcp.list_tools("work")
detail = await mcp.describe_tool("work", "find_issues")
print(detail["inputSchema"])
result = await mcp.call_tool("work", "find_issues", {"query": "open"})
```

- `search_tools(query, connection_id=None, limit=20)` matches names and descriptions. With a connection ID, errors propagate to the caller. With no ID, Pylon searches up to eight connected servers in registry order. A failed lookup appears in `unavailable` with a fixed diagnostic. The limit is 1–50 across all matches. `truncated` signals that the limit was reached or servers remain.
- `list_tools(server)` and `describe_tool(connection_id, tool)` return live names, descriptions and `inputSchema`. Disabled tools are omitted from listings. A direct lookup of a known disabled tool raises `PermissionError`. An unknown name raises `KeyError`. Schema fields such as `tokenCount` keep their original names.
- `status(servers, timeout_ms=5000)` returns a tool summary or a safe error per requested server. Deadlines are independent. A timeout does not reset another caller's connection.
- `call_tool(server, tool, arguments=None)` uses the same host call as `await mcp.call(...)`, including the existing tool hooks, approvals, cancellation and result mapping. Structured content takes precedence. A server-reported tool failure raises `McpToolError`.
- Existing synchronous `mcp.servers()`, `mcp.tools(server)`, `mcp.search(query)` and `mcp.describe(server, tool)` remain available, including their original field spellings such as `input_schema`. The Python attribute proxy continues to work for unambiguous names.

## Browse service metadata

```python
page = await mcp.list_plugins(connection_status="not_connected", limit=10)
while True:
    print([p["label"] for p in page["plugins"]])
    if page["nextCursor"] is None:
        break
    page = await mcp.list_plugins("not_connected", limit=10, cursor=page["nextCursor"])
print(await mcp.search_plugins("productivity"))
```

The MCP catalog lists services. Pylon extension packages have their own `/plugins` management surface. Service metadata comes from the current trusted registry, three offline descriptions for Linear, Notion and Slack, and the optional user file `$PYLON_HOME/mcp-services.json`. The first entry for a service ID wins in that order. Live configured servers always retain their actual names. The catalog performs no authentication, network probe or installation.

```json
{
  "version": 1,
  "entries": [
    {
      "server": "reports",
      "label": "Reports",
      "category": "Analytics",
      "description": "Find dashboard summaries",
      "aliases": ["metrics"],
      "publisher": "Data team"
    }
  ]
}
```

Local metadata accepts up to 50 entries in 256 KiB. Use a unique Pylon server name of 1–32 lowercase letters, digits, underscores or hyphens. The host only reads the metadata fields shown. Supplying a URL, credentials or a connected status here has no effect. A malformed local catalog reports an error on catalog operations. Existing connections remain usable.

`list_plugins` defaults to 50 cards, with a maximum of 200. Connected services sort first. Filter by `connected` or `not_connected`, and reuse the returned decimal cursor with the same filter. The list is live, so start over after changes. `search_plugins(query, limit=10)` searches metadata and aliases, returns up to 50 matches and always ends with a null cursor. Both return `plugins` and `nextCursor`. Only live services have dispatchable `connectionIds`. The catalog does not initiate OAuth, so `connectable` is false. Use `pylon-agent mcp add` to configure a server and `pylon-agent mcp login NAME` for a configured HTTP service using browser OAuth. The SDK never grants trust.

## Trust and live discovery

Review project definitions from `.mcp.json` and project plugins in `/mcp`. Until trusted, a project server contributes no connection or tools. Catalog records cannot change a configured command, HTTP endpoint, headers or permissions. New discovery records omit credentials, URLs, commands, logs and raw startup errors. Server-provided schemas, descriptions and results are still untrusted data.

In an MCP server definition, `enabled_tools` or `enabledTools` restricts visibility to those exact names. An empty list permits no tools. Use one spelling per server. `disabled_tools` and `disabledTools` exclude names even if explicitly enabled. The same checks apply to prompt summaries, discovery and calls. A tool marked read-only follows Pylon's read-only MCP policy. Other tools use the current permission mode. A pending approval cannot be applied to a replaced or reconnected server. Discover the tool again and inspect the new destination before retrying.

Pylon follows MCP `tools/list` cursors for up to 25 pages. A malformed, repeated or excessive cursor fails discovery. A failed refresh keeps the last complete inventory. The SDK reads the daemon registry and sends calls through its existing transports. It does not launch a second MCP client, download a remote catalog or create additional accounts.
