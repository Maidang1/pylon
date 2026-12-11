const std = @import("std");
const j = @import("state/state_json.zig");
const Allocator = std.mem.Allocator;
const Value = j.Value;
const text = j.text;
fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn glyph(status: []const u8) []const u8 {
    if (eq(status, "running")) return "●";
    if (eq(status, "queued")) return "…";
    if (eq(status, "done")) return "✓";
    if (eq(status, "failed")) return "✗";
    if (eq(status, "killed")) return "■";
    return "?";
}
pub fn task(a: Allocator, r: Value) ![]const u8 {
    const elapsed = @max(0, j.int(r, "elapsed_ms"));
    return a.print("{s} {s} [{s} · {s} · {d}.{d}s]  {s}", .{ glyph(text(r, "status")), text(r, "name"), text(r, "status"), text(r, "kind"), @divTrunc(elapsed, 1000), @mod(@divTrunc(elapsed, 100), 10), text(r, "cmd") });
}
pub const Node = struct { row: Value, depth: usize };
pub fn tree(a: Allocator, nodes: []const Value) ![]const Node {
    var out: std.ArrayList(Node) = .empty;
    for (nodes) |node| {
        const parent = text(node, "parent_session_id");
        if (parent.len > 0 and for (nodes) |other| {
            if (eq(parent, text(other, "session_id"))) break true;
        } else false) continue;
        try branch(a, &out, nodes, node, 0);
    }
    return out.items;
}
fn branch(a: Allocator, out: *std.ArrayList(Node), nodes: []const Value, node: Value, depth: usize) !void {
    try out.append(a, .{ .row = node, .depth = depth });
    const id = text(node, "session_id");
    if (id.len > 0) for (nodes) |child| {
        if (eq(text(child, "parent_session_id"), id)) try branch(a, out, nodes, child, depth + 1);
    };
}
pub fn list(a: Allocator, v: Value, separator: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (j.items(v)) |item| if (item == .string) {
        try parts.append(a, item.string);
    };
    return std.mem.join(a, separator, parts.items);
}
pub fn skill(a: Allocator, r: Value) ![]const u8 {
    const origin = text(r, "visibility_origin");
    const shadow = text(r, "shadowed_by");
    const hint = text(r, "argument_hint");
    const err = text(r, "error");
    return a.print("/{s} [{s}{s}] [{s}]{s}{s}{s} {s} {s}", .{ text(r, "name"), text(r, "visibility"), if (origin.len > 0 and !eq(origin, "default")) try a.print("@{s}", .{origin}) else "", text(r, "source"), if (eq(text(r, "context"), "fork")) " [fork]" else "", if (shadow.len > 0) try a.print(" [shadowed by {s}]", .{shadow}) else "", if (err.len > 0) try a.print(" [INVALID: {s}]", .{err}) else "", hint, text(r, "description") });
}
pub fn skillDetails(a: Allocator, snapshot: Value, row: Value, expanded: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    if (j.flag(snapshot, "index_truncated")) try out.writer.writeAll("Skill index exceeds 8 KB. Descriptions omitted from the system prompt.\n");
    for (j.items(j.get(snapshot, "diagnostics"))) |v| if (v == .string) {
        try out.writer.print("⚠ {s}\n", .{v.string});
    };
    if (row == .null) try out.writer.writeAll("No skills discovered.") else if (expanded) {
        try out.writer.print("Path: {s}\n", .{text(row, "path")});
        const ignored = try list(a, j.get(row, "ignored_fields"), ", ");
        if (ignored.len > 0) try out.writer.print("Ignored fields: {s}\n", .{ignored});
        try out.writer.writeAll(text(row, "body"));
    }
    return std.mem.trimEnd(u8, out.written(), "\n");
}
pub fn server(a: Allocator, r: Value) ![]const u8 {
    const target = if (eq(text(r, "transport"), "http")) text(r, "url") else text(r, "command");
    return a.print("{s} [{s}{s}] [{s} · {s}] · {d} tools  {s}", .{ text(r, "name"), text(r, "status"), if (j.flag(r, "trust_pending")) " · needs approval" else "", text(r, "source"), text(r, "transport"), j.int(r, "tools_count"), target });
}
pub fn serverDetails(a: Allocator, snapshot: Value, row: Value, expanded: bool) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    for (j.items(j.get(snapshot, "diagnostics"))) |v| if (v == .string) {
        try out.writer.print("⚠ {s}\n", .{v.string});
    };
    if (row == .null) try out.writer.writeAll("No MCP servers configured (.mcp.json or ~/.pylon/config.json).") else {
        for ([_][]const u8{ "error", "stderr" }) |key| {
            const val = text(row, key);
            if (val.len > 0) try out.writer.print("{s}: {s}\n", .{ key, val });
        }
        if (expanded) {
            const tools = j.items(j.get(row, "tools"));
            try out.writer.print("Tools on {s} ({d}):\n", .{ text(row, "name"), tools.len });
            if (tools.len == 0) try out.writer.writeAll("No tools advertised.");
            for (tools) |tool| try out.writer.print("[{s}] {s}{s}  {s}\n", .{ if (j.flag(tool, "read_only")) "ro" else "rw", text(tool, "name"), if (j.flag(tool, "disabled")) " (disabled)" else "", text(tool, "description") });
        }
    }
    return std.mem.trimEnd(u8, out.written(), "\n");
}
