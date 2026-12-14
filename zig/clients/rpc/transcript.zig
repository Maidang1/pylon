//! Display history has different boundaries from the model's current context.
//! The same opaque row IDs are used by attach, get_messages and get_session_messages.
const std = @import("std");
const core = @import("../shared/client.zig");
const messages = @import("messages.zig");
const S = []const u8;
const A = std.mem.Allocator;
const V = core.Value;
const eq = core.eq;
const field = core.field;
const text = core.text;
const dimensions = @import("image_dimensions.zig");

pub fn rowId(a: A, session: S, index: usize) !S {
    return a.print("{s}:history:{d}", .{ session, index });
}

fn position(b: anytype, page: V, key: S, len: usize) !?usize {
    if (field(page, key) == .null) return null;
    const raw = text(page, key);
    const prefix = try b.ctx.allocator.print("{s}:history:", .{b.session.?.id});
    if (!std.mem.startsWith(u8, raw, prefix)) return b.fail("History branch changed");
    const index = std.fmt.parseUnsigned(usize, raw[prefix.len..], 10) catch return b.fail("History branch changed");
    if (index >= len) return b.fail("History branch changed");
    return index;
}

pub fn leafId(b: anytype, request: V) !V {
    try b.conn.sendCommand(.{ .@"session.tree" = .{} });
    const entries = field(try b.wait("session.tree_result"), "entries");
    if (entries != .array) return b.fail("Missing session tree entries from pylond");
    const wanted = field(request, "historyLeafId");
    var it = std.mem.reverseIterator(entries.array.items);
    while (it.next()) |entry| {
        if (!core.boolean(entry, "active")) continue;
        const id = try b.ctx.allocator.print("{d}", .{core.integer(entry, "id")});
        if (wanted == .null or (wanted == .string and eq(wanted.string, id))) return .{ .string = id };
    }
    if (wanted != .null) return b.fail("History branch changed");
    return .null;
}

// A tool result can follow unrelated display rows. Pair by call ID within
// one page of the cut, so a missing result cannot pull in unbounded history.
fn cutAt(a: A, rows: []const V, cut: usize, limit: usize) !usize {
    if (cut == 0 or cut >= rows.len) return cut;
    var boundary = cut;
    while (boundary > 0) : (boundary -= 1) {
        const role = text(rows[boundary], "role");
        if (!eq(role, "custom") and !eq(role, "toolResult")) break;
    }
    const Pair = struct { call: usize, result: usize };
    var pending: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    var pairs: std.ArrayList(Pair) = .empty;
    const from = boundary -| limit;
    for (rows[from..@min(rows.len, cut +| limit +| 1)], from..) |row, i| {
        if (eq(text(row, "role"), "toolResult")) {
            const stack = pending.getPtr(text(row, "toolCallId")) orelse continue;
            if (stack.pop()) |call| try pairs.append(a, .{ .call = call, .result = i });
        } else if (eq(text(row, "role"), "assistant")) {
            const content = field(row, "content");
            if (content != .array) continue;
            for (content.array.items) |part| {
                if (!eq(text(part, "type"), "toolCall")) continue;
                const slot = try pending.getOrPut(a, text(part, "id"));
                if (!slot.found_existing) slot.value_ptr.* = .empty;
                try slot.value_ptr.append(a, i);
            }
        }
    }
    var it = std.mem.reverseIterator(pairs.items);
    while (it.next()) |pair| {
        if (pair.call < boundary and pair.result >= boundary) boundary = pair.call;
    }
    return boundary;
}

pub fn tailStart(a: A, rows: []const V, limit: usize) !usize {
    return cutAt(a, rows, rows.len -| limit, limit);
}

pub fn display(a: A, rows: []const V, elide: bool) ![]const V {
    if (!elide) return rows;
    const copy = try a.dupe(V, rows);
    for (copy) |*row| {
        if (!eq(text(row.*, "role"), "toolResult")) continue;
        const original = field(row.*, "content");
        if (original != .array) continue;
        // Copy just the containers we change. Re-encoding a restored tool
        // result would duplicate its entire base64 payload before elision.
        var content = std.json.Array.init(a);
        try content.appendSlice(original.array.items);
        for (content.items) |*part| {
            const kind = text(part.*, "type");
            const data = text(part.*, "data");
            if ((!eq(kind, "image") and !eq(kind, "video")) or data.len == 0) continue;
            const mime = field(part.*, "mimeType");
            if (mime != .string) continue;
            part.object = try part.object.clone(a);
            try part.object.put(a, "data", .{ .string = "" });
            try part.object.put(a, "elidedBytes", .{ .integer = @intCast(data.len) });
            if (eq(kind, "image")) {
                if (dimensions.read(data, mime.string)) |pixels| {
                    try part.object.put(a, "widthPx", .{ .integer = pixels.width });
                    try part.object.put(a, "heightPx", .{ .integer = pixels.height });
                }
            }
        }
        row.object = try row.object.clone(a);
        try row.object.put(a, "content", .{ .array = content });
    }
    return copy;
}

pub fn get(b: anytype, p: V) !void {
    const s = b.session.?;
    const a = b.ctx.allocator;
    const page = field(p, "page");
    const caps = field(p, "capabilities");
    var elide = false;
    if (caps == .array) for (caps.array.items) |item| {
        if (item == .string and eq(item.string, "elide_snapshot_images")) elide = true;
    };
    if (page == .null) return b.send(.{ .messages = try display(a, s.history.rows.items, elide) });
    const direction = text(page, "from");
    const count = field(page, "limit");
    if (count != .integer or count.integer < 0 or (!eq(direction, "start") and !eq(direction, "end"))) return b.fail("Expected page.from start or end and a non-negative page.limit");
    const leaf = try leafId(b, p);
    const rows = try s.history.transcript(a);
    const limit: usize = @intCast(count.integer);
    var start: usize = 0;
    var end = rows.len;
    var more = false;
    if (eq(direction, "end")) {
        end = try position(b, page, "before", rows.len) orelse rows.len;
        start = try tailStart(a, rows[0..end], limit);
        more = start > 0;
    } else {
        if (try position(b, page, "after", rows.len)) |anchor| start = anchor + 1;
        end = try position(b, page, "until", rows.len) orelse rows.len;
        if (start > end) return b.fail("History branch changed");
        if (end - start > limit) {
            const cut = try cutAt(a, rows[0..end], start + limit, limit);
            if (limit == 0 or cut > start) {
                more = true;
                end = @max(cut, start);
            }
        }
    }
    try b.send(.{
        .messages = try display(a, rows[start..end], elide),
        .firstEntryId = if (start < end) V{ .string = try rowId(a, s.id, start) } else V.null,
        .lastEntryId = if (start < end) V{ .string = try rowId(a, s.id, end - 1) } else V.null,
        .more = more,
        .historyLeafId = if (leaf == .null) V{ .string = "" } else leaf,
    });
}

const budget = 512 * 1024;
pub const Stream = struct {
    id: S,
    messageCount: usize,
    targetChunkBytes: usize = budget,
};

pub fn stream(b: anytype, header: anytype, info: Stream, rows: []const V) !void {
    const ctx = b.ctx;
    const id = b.session.?.id;
    try messages.write(ctx, .{ .type = "session_snapshot_begin", .activeSessionId = id, .snapshotId = info.id, .snapshot = header, .messageCount = info.messageCount, .targetChunkBytes = budget, .purpose = "attach" });
    var first: usize = 0;
    var index: usize = 0;
    while (first < rows.len) {
        var end = first;
        var bytes: usize = 0;
        while (end < rows.len) : (end += 1) {
            const size = (try core.stringify(ctx.allocator, rows[end])).len + @as(usize, @intFromBool(end != first));
            if (end != first and bytes + size > budget) break;
            bytes += size;
        }
        try messages.write(ctx, .{ .type = "session_snapshot_chunk", .activeSessionId = id, .snapshotId = info.id, .index = index, .messages = rows[first..end] });
        index += 1;
        first = end;
    }
    try messages.write(ctx, .{ .type = "session_snapshot_end", .activeSessionId = id, .snapshotId = info.id, .chunkCount = index, .lastEventSequence = header.lastEventSequence, .lastEventCursor = header.lastEventCursor });
}
