//! Prime daemon resource views. Never forward raw skill, MCP or trace payloads.
const std = @import("std");
const core = @import("../shared/client.zig");
const messages = @import("messages.zig");
const iso = @import("../acp/acp_protocol.zig").isoDate;
const sameWorkspace = @import("../../core/fs.zig").sameWorkspace;
const S = []const u8;
const V = std.json.Value;
const eq = core.eq;
const field = core.field;
const text = core.text;
const num = core.integer;
const boolean = core.boolean;
const empty: []const V = &.{};

pub const Method = enum {
    get_resource_snapshot,
    get_system_prompt,
    get_tool_definition,
    get_mcp_connections,
    list_saved_sessions,
    search_session_content,
};

pub fn handle(b: anytype, p: std.json.Value, method: Method) !void {
    switch (method) {
        .get_resource_snapshot => try snapshot(b),
        .get_system_prompt => {
            const prompt = try inspect(b);
            const body = text(prompt, "text");
            // The native MCP index can embed a transport's raw failure detail.
            const mcp = segment(prompt, "mcp");
            if (std.mem.indexOf(u8, mcp, ": failed — ") != null) {
                const start = @intFromPtr(mcp.ptr) - @intFromPtr(body.ptr);
                const safe = try std.mem.concat(b.ctx.allocator, u8, &.{ body[0..start], "\n[MCP diagnostics omitted]\n", body[start + mcp.len ..] });
                return b.send(.{ .systemPrompt = safe });
            }
            try b.send(.{ .systemPrompt = body });
        },
        .get_tool_definition => {
            if (field(p, "name") != .string) return b.fail("get_tool_definition requires a name");
            const schema = @import("../../core/protocol/tool_schema.zig").PTC_TOOL_SCHEMA_JSON;
            const tools = try std.json.parseFromSliceLeaky(V, b.ctx.allocator, schema, .{});
            for (tools.array.items) |tool| {
                const name = text(tool, "name");
                if (eq(name, text(p, "name"))) return b.send(.{ .toolDefinition = .{
                    .name = name,
                    .label = name,
                    .description = text(tool, "description"),
                    .parameters = field(tool, "parameters"),
                } });
            }
            try b.send(struct {}{});
        },
        .get_mcp_connections => try connections(b),
        .list_saved_sessions => try list(b, p),
        .search_session_content => try search(b, p),
    }
}

fn inspect(b: anytype) !V {
    try b.conn.sendCommand(.{ .@"prompt.inspect" = .{} });
    const reply = try b.wait("prompt.instructions");
    if (field(reply, "text") != .string) return b.fail("Invalid daemon prompt");
    return reply;
}

// Prompt breakdown lengths are Unicode code points, not byte offsets.
fn segment(prompt: V, name: S) S {
    const parts = field(prompt, "segments");
    if (parts != .array) return "";
    var rest = text(prompt, "text");
    for (parts.array.items) |part| {
        const chunk = @import("../../core/text.zig").prefix(rest, @intCast(num(part, "chars")));
        if (eq(text(part, "name"), name)) return chunk;
        rest = rest[chunk.len..];
    }
    return "";
}

fn optional(s: S) ?S {
    return if (s.len == 0) null else s;
}

fn artifact(b: anytype, kind: S, path: S) !?V {
    if (path.len == 0) return null;
    const a = b.ctx.allocator;
    const id = b.session.?.id;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(try a.print("{s}\x00{s}\x00{s}", .{ id, kind, path }), &digest, .{});
    const root = std.mem.trimEnd(u8, b.ctx.paths.workspace, "/");
    const inside = std.mem.startsWith(u8, path, root) and path.len > root.len + 1 and path[root.len] == '/';
    const logical = if (inside) path[root.len + 1 ..] else std.fs.path.basename(path);
    return try messages.value(a, .{
        .id = try a.print("artifact_{s}", .{std.fmt.bytesToHex(digest[0..8].*, .lower)}),
        .sessionId = id,
        .type = kind,
        .logicalPath = logical,
        .relativePath = if (inside and logical[0] != '.') @as(?S, logical) else null,
    });
}

fn snapshot(b: anytype) !void {
    const a = b.ctx.allocator;
    try b.conn.sendCommand(.{ .@"skills.list" = .{} });
    const rows = field(try b.wait("skills.state"), "skills");
    if (rows != .array) return b.fail("Invalid daemon skills");
    var skills: std.ArrayList(V) = .empty;
    var prompts: std.ArrayList(V) = .empty;
    for (rows.array.items) |row| {
        if (!messages.userVisible(row)) continue;
        const skill = eq(text(row, "kind"), "skill");
        const path = text(row, "path");
        const source = text(row, "source");
        const scope: S = if (std.mem.endsWith(u8, source, "project")) "project" else if (eq(source, "explicit")) "temporary" else "user";
        const origin: S = if (field(row, "plugin") == .string or eq(source, "bundled")) "package" else "topLevel";
        const target = if (skill) &skills else &prompts;
        try target.append(a, try messages.value(a, .{
            .name = text(row, "name"),
            .filePath = path,
            .description = optional(text(row, "description")),
            .argumentHint = if (skill) null else optional(text(row, "argument_hint")),
            .sourceInfo = .{ .path = path, .source = optional(text(row, "plugin")) orelse "local", .scope = scope, .origin = origin, .baseDir = text(row, "dir") },
            .artifact = try artifact(b, if (skill) "skill" else "prompt", path),
        }));
    }
    var files: std.ArrayList(V) = .empty;
    var lines = std.mem.splitScalar(u8, segment(try inspect(b), "context"), '\n');
    while (lines.next()) |line| {
        for ([_]S{ "## Project instructions (", "## Conditional rule (" }) |prefix| {
            if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, ")")) continue;
            const path = line[prefix.len .. line.len - 1];
            try files.append(a, try messages.value(a, .{ .path = path, .artifact = try artifact(b, "context_file", path) }));
        }
    }
    try b.send(.{ .contextFiles = files.items, .skills = skills.items, .prompts = prompts.items, .themes = empty, .diagnostics = .{ .skills = empty, .prompts = empty, .themes = empty } });
}

fn connections(b: anytype) !void {
    const a = b.ctx.allocator;
    try b.conn.sendCommand(.{ .@"mcp.list" = .{} });
    const servers = field(try b.wait("mcp.state"), "servers");
    if (servers != .array) return b.fail("Invalid daemon MCP roster");
    var roster: std.ArrayList(V) = .empty;
    var services: std.ArrayList(V) = .empty;
    for (servers.array.items) |server| {
        // Same visibility as the kernel's mcp.list_connections.
        if (!boolean(server, "trusted") or !boolean(server, "enabled")) continue;
        const name = text(server, "name");
        const oauth = boolean(server, "oauth");
        const ready = eq(text(server, "status"), "ready");
        const transport = text(server, "transport");
        try roster.append(a, try messages.value(a, .{
            .server = name,
            .label = name,
            .connected = ready,
            .usesOauth = oauth,
            .authKind = if (oauth) "subscription" else transport,
            .transport = transport,
            .userDeclared = true,
            .generic = true,
        }));
        const ids: []const S = if (ready) &.{name} else &.{};
        try services.append(a, try messages.value(a, .{
            .serviceId = name,
            .label = name,
            .connectionIds = ids,
            .connectable = false,
            .connectionStatus = @as(S, if (ready) "connected" else "not_connected"),
            .source = "user",
            .usesOauth = oauth,
            .toolCount = if (ready) @as(?i64, num(server, "tools_count")) else null,
        }));
    }
    std.mem.sort(V, roster.items, {}, struct {
        fn less(_: void, x: V, y: V) bool {
            return std.ascii.lessThanIgnoreCase(text(x, "label"), text(y, "label"));
        }
    }.less);
    try b.send(.{ .connections = roster.items, .services = services.items, .credentials = empty, .catalogDiagnostics = empty });
}

const Saved = struct { row: V, path: S };

fn catalog(b: anytype, p: V, all: bool) ![]const Saved {
    const a = b.ctx.allocator;
    const path = b.session.?.path orelse return b.fail("Saved sessions require a persistent daemon");
    const dir = std.fs.path.dirname(path) orelse return b.fail("Invalid daemon session path");
    if (field(p, "sessionDir") != .null) {
        const requested = text(p, "sessionDir");
        if (requested.len == 0 or !sameWorkspace(a, b.ctx.io, dir, try @import("../cli/session_files.zig").absolute(b.ctx, requested)))
            return b.fail("sessionDir must match the selected daemon session directory");
    }
    try b.conn.sendCommand(.{ .@"session.list" = .{ .view = "catalog", .scope = if (all) "all" else "workspace" } });
    const rows = field(try b.wait("session.list_result"), "sessions");
    if (rows != .array) return b.fail("Invalid daemon session catalog");
    var saved: std.ArrayList(Saved) = .empty;
    for (rows.array.items) |row| {
        const file = try a.print("{s}/{s}.jsonl", .{ dir, text(row, "id") });
        // Live roots appear in the catalog before their first durable write.
        if (boolean(row, "loaded")) std.Io.Dir.cwd().access(b.ctx.io, file, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try saved.append(a, .{ .row = row, .path = file });
    }
    return saved.items;
}

const Summary = struct { count: usize = 0, matched: bool = false };

fn scan(b: anytype, id: S, query: ?S) !Summary {
    try b.conn.sendCommand(.{ .@"session.trace" = .{ .session_id = id } });
    // A catalog walk can visit many large journals. Release each trace before
    // requesting the next one, keeping errors in the caller's frame arena.
    var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer scratch.deinit();
    const frame = b.ctx.allocator;
    b.ctx.allocator = scratch.allocator();
    defer b.ctx.allocator = frame;
    errdefer if (b.ctx.last_error) |detail| {
        b.ctx.last_error = frame.dupe(u8, detail) catch "Unable to read session trace";
    };
    const entries = field(try b.wait("session.trace_result"), "entries");
    if (entries != .array) return b.fail("Invalid daemon session trace");
    var result: Summary = .{};
    for (entries.array.items) |entry| {
        const kind = text(entry, "event");
        if (eq(kind, "user.message") or eq(kind, "llm.text_done")) {
            result.count += 1;
            if (query) |q| {
                if (std.ascii.findIgnoreCase(text(field(entry, "payload"), "text"), q) != null)
                    return .{ .matched = true };
            }
        } else if (eq(kind, "ptc.exec_end")) result.count += 1;
    }
    return result;
}

fn search(b: anytype, p: V) !void {
    if (field(p, "query") != .string) return b.fail("search_session_content requires a query");
    const needle = @import("../../core/text.zig").trim(text(p, "query"));
    var ids: std.ArrayList(S) = .empty;
    if (needle.len != 0) {
        for (try catalog(b, p, false)) |saved| {
            const id = text(saved.row, "id");
            if ((try scan(b, id, needle)).matched) try ids.append(b.ctx.allocator, id);
        }
    }
    try b.send(.{ .sessionIds = ids.items });
}

fn list(b: anytype, p: V) !void {
    const a = b.ctx.allocator;
    const active = optional(text(p, "activeSessionId"));
    if (active == null and field(p, "cwd") != .string) return b.fail("The \"paths[0]\" property must be of type string, got undefined");
    const cwd = if (active != null) b.ctx.paths.workspace else try core.path(b.ctx, text(p, "cwd"));
    const limit = field(p, "limit");
    if (limit != .null and (limit != .integer or limit.integer < 0)) return b.fail("Invalid limit");
    const current = eq(text(p, "scope"), "current");
    const all = !current or !sameWorkspace(a, b.ctx.io, b.ctx.paths.workspace, cwd);
    const raw_rows = try catalog(b, if (active != null) .null else p, all);
    var filtered: std.ArrayList(Saved) = .empty;
    for (raw_rows) |saved| {
        if (current and !sameWorkspace(a, b.ctx.io, cwd, text(saved.row, "workspace"))) continue;
        try filtered.append(a, saved);
    }
    const rows = filtered.items;
    var start: usize = 0;
    if (field(p, "cursor") != .null) {
        const cursor = text(p, "cursor");
        if (!std.mem.startsWith(u8, cursor, "after:")) return b.fail("Invalid cursor");
        for (rows, 0..) |saved, i| {
            if (eq(text(saved.row, "id"), cursor[6..])) {
                start = i + 1;
                break;
            }
        } else return b.fail("Saved session cursor expired");
    }
    const total = if (limit == .null) rows.len - start else @min(rows.len - start, @as(usize, @intCast(@max(1, limit.integer))));
    const end = start + total;
    var sessions: std.ArrayList(V) = .empty;
    for (rows[start..end], 0..) |saved, index| {
        const row = saved.row;
        const workspace = text(row, "workspace");
        const id = text(row, "id");
        const local = sameWorkspace(a, b.ctx.io, b.ctx.paths.workspace, workspace);
        const count: ?usize = if (local) (try scan(b, id, null)).count else null;
        const title = text(row, "title");
        const session = try messages.value(a, .{
            .path = saved.path,
            .id = id,
            .cwd = workspace,
            .rlmDepth = 0,
            .created = try iso(a, num(row, "created_at_ms")),
            .modified = try iso(a, num(row, "updated_at_ms")),
            .messageCount = count,
            .firstMessage = text(row, "first_prompt"),
            .state = .{ .status = text(row, "status") },
            .name = if (eq(title, "New PTC Session")) null else optional(title),
        });
        try sessions.append(a, session);
        try messages.write(b.ctx, .{ .id = b.id, .type = "session_list_item", .command = b.command, .activeSessionId = active, .session = session });
        try progress(b, active, index + 1, total);
    }
    if (total > 0) try progress(b, active, total, total);
    const next: ?S = if (end < rows.len) try a.print("after:{s}", .{text(rows[end - 1].row, "id")}) else null;
    try b.send(.{ .sessions = sessions.items, .remaining = rows.len - end, .nextCursor = next });
}

fn progress(b: anytype, active: ?S, loaded: usize, total: usize) !void {
    try messages.write(b.ctx, .{
        .id = b.id,
        .type = "session_list_progress",
        .command = b.command,
        .activeSessionId = active,
        .loaded = loaded,
        .total = total,
    });
}
