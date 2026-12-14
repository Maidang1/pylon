//! Build the browsable projection without appending to, or moving, the journal.
const std = @import("std");
const v = @import("../../core/values.zig");
const fs = @import("../../core/fs.zig");
const journal = @import("journal.zig");
const Entry = @import("../../core/protocol/events.zig").TreeEntry;
const Change = @import("../../core/protocol/commands.zig").TreeLabel;
const A = std.mem.Allocator;
const S = []const u8;
pub const Label = struct { entry_id: u64, label: S, ts_ms: i64 };

fn loadLabels(a: A, io: std.Io, path: S) !std.ArrayList(Label) {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .empty,
        else => return err,
    };
    return .fromOwnedSlice(try std.json.parseFromSliceLeaky([]Label, a, raw, .{}));
}

pub fn writeLabels(a: A, io: std.Io, artifact_dir: S, labels: []const Label) !void {
    const path = try std.fs.path.join(a, &.{ artifact_dir, "tree-labels.json" });
    try fs.atomicWriteFile(a, io, path, try v.stringify(a, labels), .fromMode(0o600));
}

fn saveLabel(a: A, io: std.Io, artifact_dir: S, labels: *std.ArrayList(Label), change: Change, now: i64) !void {
    const text = std.mem.trim(u8, change.label orelse "", " \n\r\t");
    for (text) |c| if (c < 32 or c == 127) return error.ExpectedSingleLineLabel;
    for (labels.items, 0..) |old, i| {
        if (old.entry_id == change.entry_id) {
            _ = labels.orderedRemove(i);
            break;
        }
    }
    if (text.len > 0) try labels.append(a, .{ .entry_id = change.entry_id, .label = text, .ts_ms = now });
    try writeLabels(a, io, artifact_dir, labels.items);
}

const Display = struct { kind: S, text: S };

fn display(a: A, kind: journal.Kind, obj: v.Value) !?Display {
    switch (kind) {
        .turn => return .{ .kind = "user", .text = v.text(obj, "label") },
        .compaction, .branch_summary => return .{ .kind = "summary", .text = v.text(obj, "summary") },
        .session_info => {
            const text = if (v.field(obj, "title") == .string)
                try a.print("Session title · {s}", .{v.text(obj, "title")})
            else if (v.field(obj, "mode") == .string)
                try a.print("Mode · {s}", .{v.text(obj, "mode")})
            else if (v.field(obj, "archived") == .bool)
                if (v.boolean(obj, "archived")) @as(S, "Archived") else "Unarchived"
            else if (v.field(obj, "max_depth") == .integer)
                try a.print("Max depth · {d}", .{v.integer(obj, "max_depth")})
            else if (v.field(obj, "skill_visibility") == .object)
                try a.print("Skill visibility · {d} overrides", .{v.field(obj, "skill_visibility").object.count()})
            else if (v.field(obj, "first_prompt") == .string)
                try a.print("First prompt · {s}", .{v.text(obj, "first_prompt")})
            else
                return null;
            return .{ .kind = "settings", .text = text };
        },
        .usage => return .{ .kind = "settings", .text = try a.print("Usage · {d} input · {d} output", .{ v.integer(obj, "input_tokens"), v.integer(obj, "output_tokens") }) },
        .event => {},
        else => return null,
    }
    const event = v.text(obj, "event");
    const p = v.field(obj, "payload");
    if (v.eq(event, "llm.text_done") and v.text(p, "text").len > 0) return .{ .kind = "assistant", .text = v.text(p, "text") };
    if (v.eq(event, "error")) return .{ .kind = "error", .text = v.text(p, "message") };
    if (v.eq(event, "mcp.call_end")) return .{ .kind = "tool", .text = try a.print("MCP · {s} {s}", .{ v.text(p, "tool"), v.text(p, "error") }) };
    if (v.eq(event, "ptc.exec_end") or v.eq(event, "shell.exec_end")) {
        const py = v.eq(event, "ptc.exec_end");
        const output = for ([_]S{ "error", "stdout", "stderr" }) |field| {
            const value = v.text(p, field);
            if (value.len != 0) break value;
        } else "";
        return .{ .kind = "tool", .text = try a.print("{s} · {s} {s}", .{
            if (py) "Python" else "Shell", journal.utf8Prefix(v.text(p, if (py) "code" else "command"), 120), journal.utf8Prefix(output, 240),
        }) };
    }
    return null;
}

const Projection = struct {
    a: A,
    log: *const journal.Journal,
    active: *const journal.IdSet,
    labels: []const Label,
    positions: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    failure: ?anyerror = null,

    fn visit(self: *Projection, id: u64, kind: journal.Kind, obj: std.json.ObjectMap) void {
        if (self.failure != null) return;
        self.add(id, kind, .{ .object = obj }) catch |err| {
            self.failure = err;
        };
    }

    fn add(self: *Projection, id: u64, kind: journal.Kind, obj: v.Value) !void {
        const row = try display(self.a, kind, obj) orelse notice: {
            // Prime tools and branch summaries replay as text-only notices.
            if (kind != .event or !v.eq(v.text(obj, "event"), "system.notice")) return;
            for (self.labels) |label| {
                if (label.entry_id != id) continue;
                const p = v.field(obj, "payload");
                break :notice Display{ .kind = if (v.eq(v.text(p, "transcript_role"), "Tool")) "tool" else "summary", .text = v.text(p, "text") };
            }
            return;
        };
        var parent = self.log.get(id).?.parent;
        var turn: ?u64 = null;
        while (parent) |p| {
            if (self.positions.get(p)) |i| {
                turn = self.entries.items[i].turn_id;
                break;
            }
            parent = self.log.get(p).?.parent;
        }
        const text = try self.a.dupe(u8, journal.utf8Prefix(row.text, 400));
        for (text) |*c| if (c.* < 32 or c.* == 127) {
            c.* = ' ';
        };
        try self.positions.put(self.a, id, self.entries.items.len);
        try self.entries.append(self.a, .{
            .id = id,
            .parent_id = parent,
            .turn_id = if (kind == .turn) id else turn,
            .kind = row.kind,
            .text = text,
            .active = self.active.contains(id),
        });
    }
};

/// Caller holds the session log lock. Labels are keyed by immutable entry id,
/// including on inactive paths. Editing never changes the leaf or redo chain.
pub fn list(a: A, s: anytype, active: *const journal.IdSet, change: ?Change) ![]const Entry {
    const log = &s.event_log.journal;
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "tree-labels.json" });
    var labels = try loadLabels(a, s.rt.io, path);
    var view: Projection = .{ .a = a, .log = log, .active = active, .labels = labels.items };
    var ids: journal.IdSet = .empty;
    for (log.nodes.items) |node| switch (node.kind) {
        .item, .undo, .redo => continue,
        else => try ids.put(a, node.id, {}),
    };
    try log.forEachIn(&ids, &view, Projection.visit);
    if (view.failure) |err| return err;
    if (change) |edit| {
        if (!view.positions.contains(edit.entry_id)) return error.UnknownTreeEntry;
        try saveLabel(a, s.rt.io, s.artifact_dir, &labels, edit, s.rt.nowMs());
    }
    for (labels.items) |label| {
        const i = view.positions.get(label.entry_id) orelse continue;
        view.entries.items[i].label = label.label;
        view.entries.items[i].label_ts_ms = label.ts_ms;
    }
    return view.entries.items;
}
