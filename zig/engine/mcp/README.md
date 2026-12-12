# zig/engine/mcp

## Overview
Implements the Model Context Protocol (MCP) subsystem: registry configuration and trust management, JSON-RPC 2.0 framing and pending-response table, stdio subprocess transport, streamable HTTP/SSE transport, and the MCP client handshake/tool-call engine.

[Config](config.zig) loads and validates server definitions. Each [entry](server_entry.zig) owns the configuration and mutable state for one server. The [catalog](catalog.zig) constructs listings and prompt summaries, and [result](result.zig) maps tool responses to Python values and attachments.

## Interface
- `[registry.zig:MAX_MCP_INDEX_BYTES]`, `[registry.zig:MAX_TOOL_SUMMARY_CHARS]`, `[registry.zig:DEFAULT_TIMEOUT_MS]`: Index cap (`6 KiB`), tool summary cap (`120` chars), and default RPC timeout (`120_000 ms`).
- `[registry.zig:ServerSource]`, `[registry.zig:ServerStatus]`, `[registry.zig:TransportKind]`, `[registry.zig:EnvLookupFn]`, `[registry.zig:EnvLookup]`, `[registry.zig:Counts]`, `[registry.zig:ToolCallMeta]`, `[registry.zig:MappedResult]`, `[registry.zig:TrustDetails]`, `[registry.zig:BroadcastFn]`: Registry metadata, status, and result types.
- `[registry.zig:isValidServerName]`, `[registry.zig:expandEnvVars]`, & `[registry.zig:mapCallResult]`: Server name validation, `${VAR}`/`${VAR:-default}` expansion, and `CallToolResult`-to-Python/artifact mapping.
- `[registry.zig:McpRegistry]`: Registry lifecycle and query API (`init`, `deinit`, `shutdown`, `copyDiagnostics`, `startAll`, `setEnabled`, `reconnect`, `resolveTrust`, `prepareCall`, `lastErrorDup`, `callTool`, `counts`, `forEachPendingTrust`, `formatPromptIndex`, `serversJson`, `toolsJson`, `describeJson`, `searchJson`, `stateJson`).
- `[client.zig:MAX_RESULT_BYTES]`, `[client.zig:HANDSHAKE_TIMEOUT_MS]`, `[client.zig:CANCEL_NOTIFY_TIMEOUT_MS]`: `8 MiB` result cap, `30 s` handshake/list timeout, and `2 s` HTTP cancellation and server reply timeout. Stdio cancellation notices have a `25 ms` write budget.
- `[client.zig:ToolInfo]`, `[client.zig:TransportConfig]`, `[client.zig:Callbacks]`, `[client.zig:ConnectResult]`, `[client.zig:CallOutcome]`, & `[client.zig:McpClient]`: MCP client (`connect`, `closeAndDestroy`, `stderrTailDup`, `listTools`, `callTool`) handling `initialize` (`"2025-03-26"`), `notifications/initialized`, `tools/list`, `tools/call`, `notifications/cancelled`, `notifications/tools/list_changed`, `notifications/message`, `ping`, and `roots/list`.
- `[http.zig:MAX_HTTP_BODY_BYTES]`, `[http.zig:Header]`, `[http.zig:MessageCallback]`, & `[http.zig:HttpTransport]`: Streamable HTTP/SSE transport (`init`, `deinit`, `setProtocolVersion`, `post`, `closeSession`) with `8 MiB + 64 KiB` body cap.
- `[jsonrpc.zig:RpcError]`, `[jsonrpc.zig:Outcome]`, `[jsonrpc.zig:Incoming]`, `[jsonrpc.zig:buildRequest]`, `[jsonrpc.zig:buildNotification]`, `[jsonrpc.zig:buildResponse]`, `[jsonrpc.zig:buildErrorResponse]`, `[jsonrpc.zig:parseMessage]`, & `[jsonrpc.zig:PendingTable]`: JSON-RPC 2.0 codec and thread-safe pending-call table.
- `[stdio.zig:STDERR_TAIL_BYTES]`, `[stdio.zig:MAX_LINE_BYTES]`, `[stdio.zig:EnvPair]`, `[stdio.zig:Callbacks]`, & `[stdio.zig:StdioTransport]`: Process-group stdio transport (`spawn`, `sendLine`, `stderrTailDup`, `closeAndDestroy`) with `16 KiB` stderr tail and `16 MiB` line cap.

## Invariants
- `[registry.zig:McpRegistry.loadConfigs]` & `[registry.zig:McpRegistry.parseServerEntry]`: User config (`{home_dir}/config.json`) takes precedence over project config (`{workspace}/.mcp.json`); server names must match `[a-z0-9_-]{1,32}`; `timeout_ms` is clamped to `[1000, 1_800_000]`; project servers require matching `mcp_trust["{workspace}::{name}"]` or remain `.untrusted`.
A client generation belongs to one server connection. Retirement cancels pending calls and drains that client before destruction. An invocation that receives a session-expired HTTP response releases its client before reconnecting, then retries once.
- `[registry.zig:McpRegistry.formatPromptIndex]` & `[registry.zig:mapCallResult]`: Excludes `.disabled`/`.untrusted` servers from the prompt index (degrading to tool counts above `MAX_MCP_INDEX_BYTES`), treats `isError == true` or `> MAX_RESULT_BYTES` as `.mcp_err`, prefers `structuredContent`, unwraps single text blocks, and strictly validates base64 artifacts.
- `[client.zig:McpClient.connect]`, `[client.zig:McpClient.listTools]`, `[client.zig:McpClient.sendRpc]`, & `[client.zig:McpClient.closeAndDestroy]`: Enforces handshake order (`initialize` -> protocolVersion update -> `notifications/initialized` -> paginated `tools/list` capped at 128 pages), registers pending IDs before send, emits `notifications/cancelled` on timeout/cancel, and sets `closed = true` (release) before failing pending slots.
- `[http.zig:HttpTransport.post]` & `[http.zig:HttpTransport.exchange]`: Serializes `protocol_version` and `session_id` under `mutex`, forces standard MCP `Accept`/`Content-Type`/`MCP-Protocol-Version`/`Mcp-Session-Id` headers, clears `session_id` with `error.InvalidSession` on HTTP 404, and cancels the in-flight HTTP task on interruption or expiry of the shared refresh/request deadline.
- `[jsonrpc.zig:PendingTable]` & `[jsonrpc.zig:parseMessage]`: Serializes slot table under `mutex`, frees unmatched `Outcome`s in `resolve` so nothing leaks, cleans up slots on timeout/cancel in `wait`, and rejects non-integer or negative `id`s.
- [budget.zig](budget.zig) tracks one deadline across stdio writer acquisition, pipe writes, and response waiting. An interrupted partial line closes the transport so later calls cannot append to a broken frame.
- `[stdio.zig:StdioTransport.spawn]`, `[stdio.zig:StdioTransport.readerExited]`, & `[stdio.zig:StdioTransport.closeAndDestroy]`: Spawns children with `pgid = 0` and `readers_running = 2`, only lets the final exiting reader reap `child` and invoke `on_exit`, and closes stdin -> 2000 ms wait -> `SIGTERM` -> 2000 ms wait -> `SIGKILL` during teardown.

## Side Effects
- `[registry.zig:loadTrustMap]`, `[registry.zig:McpRegistry.loadConfigFile]`, & `[registry.zig:mapCallResult]`: Reads `{home_dir}/config.json` and `{workspace}/.mcp.json`, expands environment variables via `EnvLookup`, and atomically writes decoded binary artifacts (`0o600`) to `{artifact_dir}/mcp/{seq}.{ext}`.
- `[registry.zig:McpRegistry.startAll]` & `[registry.zig:McpRegistry.broadcastState]`: Spawns connection/refresh tasks on `TaskGroup` and emits `mcp.state` broadcasts.
- `[client.zig:McpClient.connect]`, `[stdio.zig:StdioTransport.spawn]`, & `[stdio.zig:StdioTransport.closeAndDestroy]`: Spawns and signals (`SIGTERM`/`SIGKILL`) MCP server subprocesses in isolated process groups, reads/writes stdio pipes, and invokes `on_tools_changed`, `on_log`, and `on_transport_exit`.
- `[http.zig:HttpTransport.post]` & `[http.zig:HttpTransport.closeSession]`: Opens HTTP/TLS connections via `std.http.Client` for `POST` and best-effort `DELETE` requests, uses unexpired credentials for shutdown, cancellation notifications and protocol replies, and logs warnings on non-2xx responses.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
