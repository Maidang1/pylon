# zig/daemon

## Overview
Implements the `pylon` Unix domain socket RPC daemon server (`DaemonServer`), managing client connections, non-blocking bounded per-client outbound queues, live socket/PID file lifecycle, and dispatch of global and session-scoped protocol commands.

## Interface
- `[server.zig:DaemonServer]`: Unix domain socket server holding `Runtime`, `socket_path`, `pid_path`, `listen_fd`, `stopping`, `owns_socket`, and mutex-guarded client list.
- `[server.zig:DaemonServer.init]` & `[server.zig:DaemonServer.deinit]`: Server constructor (registering `publish_ctx`, `publish_fn`, and `publish_ws_fn` on `Runtime`) and destructor.
- `[server.zig:DaemonServer.requestStop]`, `[server.zig:DaemonServer.closeAllClients]`, & `[server.zig:DaemonServer.listenAndServe]`: Signal-safe shutdown, client teardown, socket bind/accept loop, and startup initialization.
- `[server.zig:MAX_QUEUE_BYTES]`: Constant (`64 MiB`) bounding per-client queued outbound bytes and maximum `session.trace` response size.
- `[server.zig:DaemonServer.dispatch]`: Global RPC commands (`rpc.flush`, `workspace.select`, `session.create`, `session.attach`, `session.trace`, `session.list`, `config.models.list`, `config.get`, `config.set`) and session-scoped RPC commands (`session_actions` commands, `rlm.depth`, `long_tasks.get`, `long_tasks.handles` commands, `prompt.*`, `shell.exec`, `stream.interrupt`, `approval.resolve`, `mode.set`, `turn.list`, `session.undo`, `session.redo`, `vars.request`, `bg.list`, `bg.kill`, `compact.run`, `session.paths`, `session.inspect`, `prompt.inspect`, `consult.*`, `review.run`, `refine.*`, `skills.*`, `skill.invoke`, `mcp.*`).
- `[server.zig:DaemonServer.dispatch]`: Emits outbound envelope types including `error`, `rpc.flushed`, `workspace.selected`, `session.attached`, `session.trace_result`, `session.list_result`, `config.models.result`, `config.snapshot`, `system.notice`, `rlm.depth_result`, `long_tasks.state`, `prompt.received`, `prompt.stopped`, `turn.accepted`, `mode.changed`, `turn.list_result`, `vars.snapshot`, `bg.task_update`, `session.paths_result`, `session.snapshot`, `prompt.instructions`, `consult.*`, `skills.state`, `refine.revisions`, `mcp.state`, `rlm.tree_update`, `approval.request`, and `mcp.trust_request`.

## Invariants
- `[server.zig:DaemonServer.deinit]`: Must be called only after `rt.deinit()` has joined all connection threads; deletes `socket_path` and `pid_path` only when `owns_socket` is `true`.
- `[server.zig:DaemonServer.listenAndServe]`: Probes `UnixAddress.connect` first and returns `error.AlreadyRunning` if a live daemon responds rather than overwriting an active socket.
- `[server.zig:DaemonServer.requestStop]`: Async-signal-safe shutdown storing `stopping = true` (release) and calling `std.c.shutdown(fd, 2)` on `listen_fd` (acquire).
- `[server.zig:ClientConn.enqueue]` & `[server.zig:ClientConn.writerLoop]`: `enqueue` never blocks on socket I/O and closes slow clients exceeding `MAX_QUEUE_BYTES`; `writerLoop` terminates every frame with `\n` and resets `writer_running = false` before broadcasting `cond`.
- `[server.zig:DaemonServer.attach]`: Acquires `s.file_mutex` before `server.clients_mutex` when attaching a client and replaying history via `s.replayLocked` so clients observe every event once in `seq` order; clears `conn.consult` when switching sessions.
- `[server.zig:DaemonServer.targetSession]` & `[server.zig:DaemonServer.reply]`: Session-scoped commands use `conn.attached` or lazily attach to `rt.sessions.latest(conn.workspace)` (`error.NoSession` if none); direct/broadcast replies outside a session stream use `seq = 0`.
- `[server.zig:DaemonServer.dispatch]`: Enforces pre-checks per command (`workspace.select` requires no attached session and an openable absolute directory; `session.trace` enforces `MAX_QUEUE_BYTES`; turn-spawning commands acquire `s.tryBegin`/`s.tryBeginPrompt` and release on failure; `session.undo`/`session.redo` operate on `s.root()` and reject active background tasks unless `kill_bg = true`; `skills.set_visibility` restricts scope to `session`/`project`/`user`; `mcp.trust` restricts decision to `allow`/`reject`).

## Side Effects
- `[server.zig:DaemonServer.init]`: Registers global publish hooks (`publish_ctx`, `publish_fn`, `publish_ws_fn`) on `Runtime`.
- `[server.zig:DaemonServer.listenAndServe]`, `[server.zig:DaemonServer.writePidFile]`, & `[server.zig:DaemonServer.deinit]`: Create/chmod (`0o700`/`0o600`) socket directories, unlink stale sockets, bind/listen on the Unix socket, atomically write/delete PID and socket files, initialize the default workspace, restore long tasks, and spawn `long_tasks.drive` and `clientLoop` threads.
- `[server.zig:ClientConn.writerLoop]`, `[server.zig:ClientConn.closeLocked]`, & `[server.zig:DaemonServer.requestStop]`: Perform Unix socket read/write/flush and `shutdown` operations.
- `[server.zig:DaemonServer.startModelLookup]`: Spawns background `modelLookup` HTTP requests via `models.list`.
- `[server.zig:DaemonServer.dispatch]`: Mutates workspace/session/config/MCP/skill/task state, persists config/skill/MCP/trust files, spawns turn/rewind/consult/review/refine worker threads, and cancels/kills background tasks.

## Verification
- Run: `cd zig && zig build test` (or `bun run test:zig`)
