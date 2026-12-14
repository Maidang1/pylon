//! Kernel discovery never returns the raw registry, credentials, commands,
//! endpoint URLs, transport diagnostics or trust records. Catalog metadata
//! cannot start a server, change an endpoint or authorize a tool.
const std = @import("std");
const Registry = @import("registry.zig").McpRegistry;
const Server = @import("server_entry.zig").ServerEntry;
const Token = @import("../../core/process.zig").CancelToken;
const frames = @import("../../core/protocol/frames.zig");
const A = std.mem.Allocator;
const S = []const u8;
const Args = std.json.ObjectMap;
const eq = std.mem.eql;
const Status = enum { connected, not_connected };
const Source = enum { user, project, acp, catalog };

pub fn handles(tool: S) bool {
    for ([_]S{ "mcp.list_plugins", "mcp.search_plugins", "mcp.list_connections", "mcp.list_tools", "mcp.describe_tool", "mcp.search_tools" }) |name|
        if (eq(u8, tool, name)) return true;
    return false;
}

const Service = struct {
    server: S,
    label: S,
    aliases: []const S = &.{},
    description: ?S = null,
    publisher: ?S = null,
    category: ?S = null,
};

// Prime's three compiled catalog services. A suggestion never registers a
// transport. Explicitly configured servers keep their own identity.
const builtins = [_]Service{
    .{ .server = "linear", .label = "Linear", .aliases = &.{"linear-app"}, .category = "Productivity", .publisher = "Linear", .description = "Find issues, projects and initiatives." },
    .{ .server = "notion", .label = "Notion", .aliases = &.{"notion-workspace"}, .category = "Productivity", .publisher = "Notion", .description = "Search workspace pages, notes and databases." },
    .{ .server = "slack", .label = "Slack", .category = "Productivity", .publisher = "Slack", .description = "Find messages, channels and discussion threads." },
};

fn localServices(registry: *Registry, a: A) ![]const Service {
    const path = try a.print("{s}/mcp-services.json", .{registry.home_dir});
    const cwd = std.Io.Dir.cwd();
    const stat = cwd.statFile(registry.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    if (stat.kind != .file or stat.size > 256 * 1024) return error.InvalidMcpServiceCatalog;
    const bytes = try cwd.readFileAlloc(registry.io, path, a, .limited(256 * 1024));
    const Catalog = struct { version: u8, entries: []const Service };
    const catalog = std.json.parseFromSliceLeaky(Catalog, a, bytes, .{ .ignore_unknown_fields = true }) catch return error.InvalidMcpServiceCatalog;
    if (catalog.version != 1 or catalog.entries.len > 50) return error.InvalidMcpServiceCatalog;
    for (catalog.entries) |entry| {
        if (!@import("config.zig").isValidServerName(entry.server) or entry.label.len == 0) return error.InvalidMcpServiceCatalog;
    }
    return catalog.entries;
}

const Plugin = struct {
    serviceId: S,
    label: S,
    connectionStatus: Status,
    connectionIds: []const S,
    source: Source,
    connectable: bool = false,
    state: ?S = null,
    toolCount: ?usize = null,
    aliases: []const S = &.{},
    description: ?S = null,
    publisher: ?S = null,
    category: ?S = null,
    setupHint: ?S = null,

    fn matches(self: Plugin, query: S) bool {
        for ([_]S{ self.serviceId, self.label, self.description orelse "", self.category orelse "", self.publisher orelse "" }) |field|
            if (std.ascii.findIgnoreCase(field, query) != null) return true;
        for (self.aliases) |alias| if (std.ascii.findIgnoreCase(alias, query) != null) return true;
        return false;
    }

    fn less(_: void, x: Plugin, y: Plugin) bool {
        if (x.connectionStatus != y.connectionStatus) return x.connectionStatus == .connected;
        return std.mem.lessThan(u8, x.serviceId, y.serviceId);
    }
};

const Connection = struct {
    connectionId: S,
    serviceId: S,
    label: S,
    status: Status,
    state: S,
    source: Source,
    transport: S,
    toolCount: ?usize,
};

fn visibleCount(e: *Server) ?usize {
    if (e.status != .ready) return null;
    var count: usize = 0;
    for (e.tools.items) |tool| {
        if (!e.isToolDisabled(tool.name)) count += 1;
    }
    return count;
}

fn limit(args: Args, default: usize, max: usize) !usize {
    const value = args.get("limit") orelse return default;
    if (value != .integer or value.integer < 1 or value.integer > max) return error.InvalidLimit;
    return @intCast(value.integer);
}

fn needle(args: Args) !S {
    const query = std.mem.trim(u8, frames.getStringField(args, "query") orelse "", " \t\r\n");
    if (query.len == 0) return error.EmptyQuery;
    return query;
}

fn page(a: A, scratch: A, cards: []Plugin, search: bool, args: Args) ![]u8 {
    const maximum = if (search) try limit(args, 10, 50) else try limit(args, 50, 200);
    const query = if (search) try needle(args) else null;
    const filter = if (!search and args.contains("connectionStatus"))
        std.meta.stringToEnum(Status, frames.getStringField(args, "connectionStatus") orelse "") orelse return error.InvalidConnectionStatus
    else
        null;
    var skip: usize = 0;
    if (!search and args.contains("cursor")) {
        const raw = frames.getStringField(args, "cursor") orelse return error.InvalidCursor;
        if (raw.len == 0 or raw.len > 512) return error.InvalidCursor;
        for (raw) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidCursor;
        skip = std.fmt.parseInt(usize, raw, 10) catch return error.InvalidCursor;
    }
    const offset = skip;
    std.mem.sort(Plugin, cards, {}, Plugin.less);
    var plugins: std.ArrayList(Plugin) = .empty;
    var next: ?S = null;
    for (cards) |card| {
        if (filter != null and filter.? != card.connectionStatus) continue;
        if (query != null and !card.matches(query.?)) continue;
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        if (plugins.items.len == maximum) {
            if (!search) next = try scratch.print("{d}", .{offset + maximum});
            break;
        }
        try plugins.append(scratch, card);
    }
    return std.json.Stringify.valueAlloc(a, .{ .plugins = plugins.items, .nextCursor = next }, .{});
}

fn inventory(registry: *Registry, a: A, scratch: A, tool: S, args: Args) ![]u8 {
    const only_connections = eq(u8, tool, "mcp.list_connections");
    const local: []const Service = if (only_connections) &.{} else try localServices(registry, scratch);
    var cards: std.ArrayList(Plugin) = .empty;
    var connections: std.ArrayList(Connection) = .empty;
    const entries = try registry.lockCatalog(scratch);
    defer registry.unlockCatalog();
    for (entries) |e| {
        if (!e.trusted) continue;
        const source: Source = switch (e.source) {
            .user => .user,
            .project => .project,
            .acp => .acp,
        };
        const status: Status = if (e.status == .ready and e.enabled) .connected else .not_connected;
        if (only_connections) {
            if (e.enabled) try connections.append(scratch, .{
                .connectionId = e.name,
                .serviceId = e.name,
                .label = e.name,
                .status = status,
                .state = @tagName(e.status),
                .source = source,
                .transport = @tagName(e.transport),
                .toolCount = visibleCount(e),
            });
            continue;
        }
        const ids = try scratch.alloc(S, @intFromBool(status == .connected));
        if (ids.len > 0) ids[0] = e.name;
        try cards.append(scratch, .{
            .serviceId = e.name,
            .label = e.name,
            .connectionStatus = status,
            .connectionIds = ids,
            .source = source,
            .state = @tagName(e.status),
            .toolCount = visibleCount(e),
            .setupHint = if (status == .connected) null else "Check this server in /mcp.",
        });
    }
    if (only_connections) return std.json.Stringify.valueAlloc(a, .{ .connections = connections.items }, .{});
    for ([_][]const Service{ &builtins, local }, 0..) |group, idx| {
        outer: for (group) |entry| {
            for (cards.items) |card| if (eq(u8, card.serviceId, entry.server)) continue :outer;
            try cards.append(scratch, .{
                .serviceId = entry.server,
                .label = entry.label,
                .connectionStatus = .not_connected,
                .connectionIds = &.{},
                .source = if (idx == 0) .catalog else .user,
                .aliases = entry.aliases,
                .description = entry.description,
                .category = entry.category,
                .publisher = entry.publisher,
                .setupHint = "Configure a server with pylon-agent mcp add. Catalog metadata alone cannot connect.",
            });
        }
    }
    return page(a, scratch, cards.items, eq(u8, tool, "mcp.search_plugins"), args);
}

const Match = struct { connectionId: S, name: S, description: S };
const Detail = struct { name: S, description: S, inputSchema: std.json.Value };

fn live(e: *Server, a: A, scratch: A, tool: S, args: Args) ![]u8 {
    if (eq(u8, tool, "mcp.search_tools")) {
        const query = try needle(args);
        const maximum = try limit(args, 20, 50);
        var matches: std.ArrayList(Match) = .empty;
        for (e.tools.items) |t| {
            if (e.isToolDisabled(t.name)) continue;
            if (std.ascii.findIgnoreCase(t.name, query) == null and std.ascii.findIgnoreCase(t.description, query) == null) continue;
            try matches.append(scratch, .{ .connectionId = e.name, .name = t.name, .description = t.description });
            if (matches.items.len == maximum) break;
        }
        return std.json.Stringify.valueAlloc(a, matches.items, .{});
    }
    const selected = if (eq(u8, tool, "mcp.describe_tool")) frames.getStringField(args, "tool") orelse return error.MissingTool else null;
    var details: std.ArrayList(Detail) = .empty;
    for (e.tools.items) |t| {
        if (selected != null and !eq(u8, selected.?, t.name)) continue;
        if (e.isToolDisabled(t.name)) {
            if (selected != null) return error.ToolDisabled;
            continue;
        }
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, scratch, t.input_schema_json, .{});
        const detail = Detail{ .name = t.name, .description = t.description, .inputSchema = if (schema == .object) schema else .{ .object = .empty } };
        if (selected != null) return std.json.Stringify.valueAlloc(a, detail, .{});
        try details.append(scratch, detail);
    }
    if (selected != null) return error.UnknownTool;
    return std.json.Stringify.valueAlloc(a, details.items, .{});
}

pub fn run(scope: *Registry, a: A, token: *Token, tool: S, args: Args) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    if (eq(u8, tool, "mcp.list_plugins") or eq(u8, tool, "mcp.search_plugins") or eq(u8, tool, "mcp.list_connections"))
        return inventory(scope, a, scratch, tool, args);
    const name = frames.getStringField(args, "connectionId") orelse return error.UnknownServer;
    const registry = scope.forServer(name);
    registry.mutex.lockUncancelable(registry.io);
    defer registry.mutex.unlock(registry.io);
    while (true) {
        if (registry.shutting_down or token.isCancelled()) return error.Interrupted;
        const e = for (registry.servers.items) |entry| {
            if (eq(u8, entry.name, name)) break entry;
        } else return error.UnknownServer;
        if (!e.trusted) return error.ServerUntrusted;
        if (!e.enabled) return error.ServerDisabled;
        if (e.status == .ready) return live(e, a, scratch, tool, args);
        if (e.status != .connecting) return error.ServerNotReady;
        registry.cond.waitTimeout(registry.io, &registry.mutex, .{ .duration = .{ .raw = .fromMilliseconds(25), .clock = .awake } }) catch {};
    }
}
