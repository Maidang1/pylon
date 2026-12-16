# zig/daemon

## Overview
Implements `pylond`. By default it runs as a supervisor (`Supervisor`) that owns the socket, PID file and home lock, and routes each client connection to a worker process. A worker (`--worker-socket`) runs the `DaemonServer` with the engine for the root sessions it claims, on a private socket. A private `--temporary-state` daemon runs the `DaemonServer` directly in one process. `DaemonServer` manages client connections, non-blocking bounded per-client outbound queues and dispatch of global and session-scoped protocol commands. See [worker processes](../../docs/worker-process-design.md).

## Interface
- `[supervisor.zig:Supervisor]`: Accepts clients and worker control connections, forwards one client line at a time, acts on in-band `_sv.done`, `_sv.move`, `_sv.delegate` and `_sv.attached` frames, records root ownership (`claim`, `_sv.owner`, `_sv.roots`) and restarts crashed roots with backoff.
- `[worker_link.zig:WorkerLink]`: A worker's control connection; implements `ownership.Link` (claims, live roots, forwarded commands and mail) and exits the worker when the supervisor disappears.
- `[server.zig:DaemonServer]`: Unix domain socket server holding `Runtime`, `socket_path`, `pid_path`, `listen_fd`, `stopping`, `owns_socket`, and mutex-guarded client list.
- `[server.zig:DaemonServer.init]` & `[server.zig:DaemonServer.deinit]`: Server constructor (registering `publish_ctx`, `publish_fn`, and `publish_ws_fn` on `Runtime`) and destructor.
- `[server.zig:DaemonServer.requestStop]`, `[server.zig:DaemonServer.closeAllClients]`, & `[server.zig:DaemonServer.listenAndServe]`: Signal-safe shutdown, client teardown, socket bind/accept loop, and startup initialization.
- `[server.zig:MAX_QUEUE_BYTES]`: Constant (`64 MiB`) bounding per-client queued outbound bytes and maximum `session.trace` response size.
- The input loop decodes a versioned command once. The exhaustive switch in [server.zig](server.zig) routes it to the matching domain handler.
- Connection and configuration, session management, prompts and execution, scheduled tasks, consult and review, and workspace extensions each have a dispatch module. [Connection](dispatch_connection.zig), [sessions](dispatch_sessions.zig), [turns](dispatch_turns.zig), [long tasks](dispatch_long_tasks.zig), [consult](dispatch_consult.zig), [extensions](dispatch_extensions.zig)

## Invariants
- `[server.zig:DaemonServer.deinit]`: Must be called only after `rt.deinit()` has joined all connection threads; deletes `socket_path` and `pid_path` only when `owns_socket` is `true`.
- `[server.zig:DaemonServer.listenAndServe]`: Probes `UnixAddress.connect` first and returns `error.AlreadyRunning` if a live daemon responds rather than overwriting an active socket.
- `[server.zig:DaemonServer.requestStop]`: Async-signal-safe shutdown storing `stopping = true` (release) and calling `std.c.shutdown(fd, 2)` on `listen_fd` (acquire).
- `[server.zig:ClientConn.enqueue]` & `[server.zig:ClientConn.writerLoop]`: `enqueue` never blocks on socket I/O and closes slow clients exceeding `MAX_QUEUE_BYTES`; `writerLoop` terminates every frame with `\n` and resets `writer_running = false` before broadcasting `cond`.
- `[server.zig:DaemonServer.attach]`: Holds `s.event_log.mutex` while installing the subscription under `server.clients_mutex` and capturing the replay boundary. The connection writer streams the captured history before later live events. Switching sessions clears the private consult.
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
