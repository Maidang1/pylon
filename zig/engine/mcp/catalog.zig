//! Read-only views of the registered servers. Callers hold the registry lock.
const std = @import("std");
const Allocator = std.mem.Allocator;
const frames = @import("../../core/protocol/frames.zig");
const server = @import("server_entry.zig");
const ServerEntry = server.ServerEntry;
const ToolInfo = @import("client.zig").ToolInfo;

pub const MAX_MCP_INDEX_BYTES = 6 * 1024;
pub const MAX_TOOL_SUMMARY_CHARS = 120;

pub fn formatPromptIndex(a: Allocator, servers: []const *ServerEntry) ![]u8 {
    var shown_any = false;
    for (servers) |e| {
        if (e.status == .ready or e.status == .connecting or e.status == .failed) {
            shown_any = true;
            break;
        }
    }
    if (!shown_any) return a.dupe(u8, "");

    const header =
        \\## MCP servers
        \\Call MCP tools from Python through `mcp` (async). Note: MCP servers run outside the OS sandbox. `mcp.describe(server, tool)` returns a tool's input schema; read it before the first call.
        \\
    ;

    var full: std.Io.Writer.Allocating = .init(a);
    errdefer full.deinit();
    try full.writer.writeAll(header);
    for (servers) |e| {
        switch (e.status) {
            .disabled, .untrusted => continue,
            .connecting => try full.writer.print("- {s}: connecting…\n", .{e.name}),
            .failed => try full.writer.print("- {s}: failed — {s}\n", .{ e.name, e.last_error orelse "unknown error" }),
            .ready => {
                var visible_tools: std.ArrayList(*const ToolInfo) = .empty;
                defer visible_tools.deinit(a);
                for (e.tools.items) |*t| {
                    if (!e.isToolDisabled(t.name)) try visible_tools.append(a, t);
                }
                try full.writer.print("- {s} ({d} tools)", .{ e.name, visible_tools.items.len });
                if (visible_tools.items.len > 0) {
                    try full.writer.writeAll(": ");
                    for (visible_tools.items, 0..) |t, idx| {
                        if (idx > 0) try full.writer.writeAll("; ");
                        const summary = try firstSentenceAlloc(a, t.description, MAX_TOOL_SUMMARY_CHARS);
                        defer a.free(summary);
                        if (summary.len > 0) {
                            try full.writer.print("{s}: {s}", .{ t.name, summary });
                        } else {
                            try full.writer.writeAll(t.name);
                        }
                    }
                }
                try full.writer.writeByte('\n');
            },
        }
    }
    if (full.written().len <= MAX_MCP_INDEX_BYTES) {
        return full.toOwnedSlice();
    }
    full.deinit();

    // Degrade to tool counts only when over 6KB
    var compact: std.Io.Writer.Allocating = .init(a);
    errdefer compact.deinit();
    try compact.writer.writeAll(header);
    for (servers) |e| {
        switch (e.status) {
            .disabled, .untrusted => continue,
            .connecting => try compact.writer.print("- {s}: connecting…\n", .{e.name}),
            .failed => try compact.writer.print("- {s}: failed — {s}\n", .{ e.name, e.last_error orelse "unknown error" }),
            .ready => {
                var count: usize = 0;
                for (e.tools.items) |t| {
                    if (!e.isToolDisabled(t.name)) count += 1;
                }
                try compact.writer.print("- {s} ({d} tools)\n", .{ e.name, count });
            },
        }
    }
    try compact.writer.writeAll("Tool details omitted: call `mcp.search(query)` to find tools\n");
    return compact.toOwnedSlice();
}

pub fn serversJson(a: Allocator, servers: []const *ServerEntry) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    var first = true;
    for (servers) |e| {
        if (e.status == .disabled or e.status == .untrusted) continue;
        if (!first) try aw.writer.writeByte(',');
        first = false;
        var count: usize = 0;
        for (e.tools.items) |t| {
            if (!e.isToolDisabled(t.name)) count += 1;
        }
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("name", e.name);
        try o.str("status", e.status.toString());
        try o.int("tools", @intCast(count));
        try o.optStr("error", e.last_error);
        const obj = try o.finish();
        defer a.free(obj);
        try aw.writer.writeAll(obj);
    }
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

pub fn toolsJson(a: Allocator, e: *const ServerEntry) ![]u8 {
    // Detect Python attribute name collisions (`-` and `.` mapped to `_`).
    var py_counts = std.StringHashMapUnmanaged(usize).empty;
    defer {
        var it = py_counts.keyIterator();
        while (it.next()) |k| a.free(k.*);
        py_counts.deinit(a);
    }
    for (e.tools.items) |t| {
        if (e.isToolDisabled(t.name)) continue;
        const py = try toPyAttrAlloc(a, t.name);
        const gop = try py_counts.getOrPut(a, py);
        if (gop.found_existing) {
            a.free(py);
            gop.value_ptr.* += 1;
        } else {
            gop.value_ptr.* = 1;
        }
    }

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    var first = true;
    for (e.tools.items) |t| {
        if (e.isToolDisabled(t.name)) continue;
        if (!first) try aw.writer.writeByte(',');
        first = false;
        const py = try toPyAttrAlloc(a, t.name);
        defer a.free(py);
        const conflict = (py_counts.get(py) orelse 0) > 1;
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("name", t.name);
        try o.str("description", t.description);
        try o.boolean("read_only", t.read_only);
        if (conflict) try o.boolean("attr_conflict", true);
        const obj = try o.finish();
        defer a.free(obj);
        try aw.writer.writeAll(obj);
    }
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

pub fn describeJson(a: Allocator, e: *const ServerEntry, tool_name: []const u8) ![]u8 {
    if (e.status != .ready) return error.ServerNotReady;
    if (e.isToolDisabled(tool_name)) return error.ToolDisabled;
    const t = for (e.tools.items) |*ti| {
        if (std.mem.eql(u8, ti.name, tool_name)) break ti;
    } else return error.UnknownTool;

    var o = try frames.JsonObject.init(a);
    defer o.deinit();
    try o.str("name", t.name);
    try o.str("description", t.description);
    try o.boolean("read_only", t.read_only);
    try o.raw("input_schema", t.input_schema_json);
    if (t.output_schema_json) |os| try o.raw("output_schema", os);
    return o.finish();
}

pub fn searchJson(a: Allocator, servers: []const *ServerEntry, query: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    var first = true;
    for (servers) |e| {
        if (e.status != .ready) continue;
        for (e.tools.items) |t| {
            if (e.isToolDisabled(t.name)) continue;
            if (query.len > 0 and !containsIgnoreCase(t.name, query) and !containsIgnoreCase(t.description, query) and !containsIgnoreCase(e.name, query)) {
                continue;
            }
            if (!first) try aw.writer.writeByte(',');
            first = false;
            var o = try frames.JsonObject.init(a);
            defer o.deinit();
            try o.str("server", e.name);
            try o.str("name", t.name);
            try o.str("description", t.description);
            try o.boolean("read_only", t.read_only);
            const obj = try o.finish();
            defer a.free(obj);
            try aw.writer.writeAll(obj);
        }
    }
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

pub fn stateJson(a: Allocator, servers: []const *ServerEntry, diagnostics: []const []u8) ![]u8 {
    var ready_n: usize = 0;
    var enabled_n: usize = 0;
    var failed_n: usize = 0;
    for (servers) |e| {
        if (e.enabled) enabled_n += 1;
        if (e.status == .ready) ready_n += 1;
        if (e.status == .failed) failed_n += 1;
    }

    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.print("{{\"ready\":{d},\"enabled\":{d},\"failed\":{d},\"diagnostics\":[", .{ ready_n, enabled_n, failed_n });
    for (diagnostics, 0..) |d, i| {
        if (i > 0) try w.writeByte(',');
        try frames.writeJsonString(w, d);
    }
    try w.writeAll("],\"servers\":[");
    for (servers, 0..) |e, i| {
        if (i > 0) try w.writeByte(',');
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("name", e.name);
        try o.str("source", e.source.toString());
        try o.str("transport", e.transport.toString());
        try o.str("status", e.status.toString());
        try o.boolean("enabled", e.enabled);
        try o.boolean("trusted", e.trusted);
        try o.boolean("trust_pending", e.trust_pending);
        try o.optStr("error", e.last_error);
        const cmd_disp = if (e.raw_command) |c| try formatCmdLine(a, c, e.raw_args.items) else null;
        defer if (cmd_disp) |cd| a.free(cd);
        try o.optStr("command", cmd_disp);
        if (e.source != .acp) if (e.cwd) |dir| try o.str("cwd", dir);
        if (e.oauth_required) try o.boolean("oauth", true);
        try o.optStr("url", e.raw_url);

        const stderr_tail = if (e.source != .acp and e.client != null) (e.client.?.stderrTailDup() catch try a.dupe(u8, "")) else try a.dupe(u8, "");
        defer a.free(stderr_tail);
        try o.str("stderr", stderr_tail);
        try o.str("logs", e.logs.items);

        var tools_w: std.Io.Writer.Allocating = .init(a);
        defer tools_w.deinit();
        try tools_w.writer.writeByte('[');
        var t_first = true;
        var visible_count: usize = 0;
        for (e.tools.items) |t| {
            const disabled = e.isToolDisabled(t.name);
            if (!disabled) visible_count += 1;
            if (!t_first) try tools_w.writer.writeByte(',');
            t_first = false;
            var to = try frames.JsonObject.init(a);
            defer to.deinit();
            try to.str("name", t.name);
            try to.str("description", t.description);
            try to.boolean("read_only", t.read_only);
            try to.boolean("disabled", disabled);
            const tobj = try to.finish();
            defer a.free(tobj);
            try tools_w.writer.writeAll(tobj);
        }
        try tools_w.writer.writeByte(']');
        try o.int("tools_count", @intCast(visible_count));
        try o.raw("tools", tools_w.written());

        const sobj = try o.finish();
        defer a.free(sobj);
        try w.writeAll(sobj);
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

pub fn formatCmdLine(a: Allocator, cmd: []const u8, args: []const []u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try aw.writer.writeAll(cmd);
    for (args) |arg| {
        try aw.writer.writeByte(' ');
        try aw.writer.writeAll(arg);
    }
    return aw.toOwnedSlice();
}

fn toPyAttrAlloc(a: Allocator, name: []const u8) ![]u8 {
    const out = try a.dupe(u8, name);
    for (out) |*c| {
        if (c.* == '-' or c.* == '.') c.* = '_';
    }
    return out;
}

fn firstSentenceAlloc(a: Allocator, text: []const u8, max_chars: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var count: usize = 0;
    var i: usize = 0;
    var prev_space = true;
    while (i < text.len) {
        const c = text[i];
        if (c == '\r' or c == '\n' or c == '\t' or c == ' ') {
            if (!prev_space) {
                if (count >= max_chars) {
                    try aw.writer.writeAll("…");
                    break;
                }
                try aw.writer.writeByte(' ');
                count += 1;
                prev_space = true;
            }
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const next_i = @min(i + n, text.len);
        if (count >= max_chars) {
            try aw.writer.writeAll("…");
            break;
        }
        try aw.writer.writeAll(text[i..next_i]);
        count += 1;
        prev_space = false;
        if (c == '.' and (next_i == text.len or std.ascii.isWhitespace(text[next_i]))) break;
        i = next_i;
    }
    const s = std.mem.trim(u8, aw.written(), " ");
    return a.dupe(u8, s);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ------------------------------------------------------------ result mapping
