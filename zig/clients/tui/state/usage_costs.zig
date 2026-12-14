//! /context reports lifetime spend separately from the current prompt window.
//! The daemon sends each descendant's own usage in a flat tree snapshot.
const std = @import("std");
const usage = @import("../../../core/protocol/usage.zig");
const j = @import("state_json.zig");
const V = std.json.Value;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

fn money(w: *Writer, dollars: f64) !void {
    if (dollars > 0 and dollars < 0.000001) return w.writeAll("<$0.000001");
    try w.print("${d:.6}", .{dollars});
}

fn cost(w: *Writer, t: usage.Totals) !void {
    if (t.requests == 0) return w.writeAll("no model usage");
    if (t.unpriced_requests == t.requests) return w.writeAll("cost unknown");
    try w.writeAll("est. ");
    try money(w, t.known_cost_usd.total);
    if (t.unpriced_requests > 0) try w.print(" known + {d} unpriced", .{t.unpriced_requests});
}

fn details(w: *Writer, t: usage.Totals) !void {
    try w.print("{d} tokens · ", .{t.input_tokens + t.output_tokens});
    try cost(w, t);
    try w.print("\n  Uncached input {d} · cache read {d} · cache write {d} · output {d}", .{
        t.uncached(), t.cache_read_tokens, t.cache_creation_tokens, t.output_tokens,
    });
}

fn read(a: Allocator, row: V) !usage.Billing {
    const billing = j.get(row, "billing");
    if (billing == .object) return std.json.parseFromValueLeaky(usage.Billing, a, billing, .{ .ignore_unknown_fields = true });
    // Older daemons only provided token totals, sometimes rounded.
    return .{ .own = .{
        .input_tokens = @intCast(@max(0, j.int(row, "input_tokens"))),
        .output_tokens = @intCast(@max(0, j.int(row, "output_tokens"))),
        .cache_read_tokens = @intCast(@max(0, j.int(row, "cache_read_tokens"))),
        .cache_creation_tokens = @intCast(@max(0, j.int(row, "cache_creation_tokens"))),
        .requests = 1,
        .unpriced_requests = 1,
    } };
}

const Tree = struct {
    arena: Allocator,
    total: usage.Totals = .{},
    models: std.ArrayList(usage.Model) = .empty,
    complete: bool = true,
    models_complete: bool = true,

    fn add(self: *Tree, data: usage.Billing) !void {
        self.total.add(data.own);
        if (data.by_model.len == 0 and data.own.requests > 0) self.models_complete = false;
        for (data.by_model) |entry| {
            for (self.models.items) |*row| {
                if (row.matches(entry.provider, entry.model)) {
                    row.usage.add(entry.usage);
                    break;
                }
            } else try self.models.append(self.arena, entry);
        }
    }
};

pub fn describe(a: Allocator, root: V, id: []const u8, nodes: []const V) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const own = try read(a, root);
    var tree = Tree{ .arena = a };
    try tree.add(own);
    try w.writeAll("\nThis session · ");
    try details(w, own.own);
    if (nodes.len != 0) {
        try w.print("\nSubagents ({d})", .{nodes.len});
        for (nodes) |row| {
            try w.writeAll("\n  ");
            const parent = j.text(row, "parent_session_id");
            if (parent.len != 0 and !eq(u8, parent, id)) {
                for (nodes) |other| {
                    if (eq(u8, j.text(other, "session_id"), parent)) {
                        try w.print("{s} → ", .{j.text(other, "name")});
                        break;
                    }
                }
            }
            try w.print("{s} · {s} · ", .{ j.text(row, "name"), j.text(row, "status") });
            if (j.get(row, "billing") != .object and (j.get(row, "input_tokens") != .integer or j.get(row, "output_tokens") != .integer)) {
                tree.complete = false;
                try w.print("{s} · cost unknown", .{j.text(row, "tokens")});
                continue;
            }
            const child = try read(a, row);
            try tree.add(child);
            try w.print("in {d} · out {d} · read {d} · write {d} · ", .{
                child.own.input_tokens, child.own.output_tokens, child.own.cache_read_tokens, child.own.cache_creation_tokens,
            });
            try cost(w, child.own);
        }
        if (!tree.complete) {
            try w.writeAll("\nSession tree total unavailable (missing child usage)");
            return out.toOwnedSlice();
        }
        try w.writeAll("\nSession tree · ");
        try details(w, tree.total);
    }
    if (tree.models_complete and tree.models.items.len != 0) {
        try w.writeAll("\nBy model");
        for (tree.models.items) |row| {
            try w.print("\n  {s}/{s} · {d} tokens · ", .{ row.provider, row.model, row.usage.input_tokens + row.usage.output_tokens });
            try cost(w, row.usage);
        }
    }
    return out.toOwnedSlice();
}
