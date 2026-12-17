//! A native turn immediately precedes its portable assistant/call mirrors.
//! Only the producing backend can consume encrypted Responses items.
const std = @import("std");
const llm = @import("responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Map = std.json.ObjectMap;
const eql = std.mem.eql;

pub const marker = "pylon_responses_content";

pub fn isResponses(item: []const u8) bool {
    return std.mem.startsWith(u8, item, "{\"type\":\"" ++ marker ++ "\"");
}

fn str(obj: Map, key: []const u8) []const u8 {
    return frames.getStringField(obj, key) orelse "";
}

fn parts(obj: Map, key: []const u8) []const Value {
    const v = obj.get(key) orelse return &.{};
    return if (v == .array) v.array.items else &.{};
}

fn messageText(a: Allocator, item: Map) ![]const u8 {
    if (frames.getStringField(item, "content")) |s| return s;
    var text: std.ArrayList(u8) = .empty;
    for (parts(item, "content")) |part| {
        if (part != .object) continue;
        try text.appendSlice(a, frames.getStringField(part.object, "text") orelse str(part.object, "refusal"));
    }
    return text.items;
}

const Text = struct {
    commentary: std.ArrayList(u8) = .empty,
    answer: std.ArrayList(u8) = .empty,

    fn append(self: *Text, a: Allocator, item: Map, text: []const u8) !void {
        const buf = if (eql(u8, str(item, "phase"), "commentary")) &self.commentary else &self.answer;
        try buf.appendSlice(a, text);
    }

    fn portable(self: *const Text) []const u8 {
        return if (self.commentaryOnly()) self.commentary.items else self.answer.items;
    }

    fn commentaryOnly(self: *const Text) bool {
        return self.commentary.items.len != 0 and @import("../../core/text.zig").trim(self.answer.items).len == 0;
    }
};

fn compatible(cfg: llm.Config, obj: Map) bool {
    const model = frames.getStringField(obj, "model") orelse return false;
    const base = frames.getStringField(obj, "base_url") orelse return false;
    return cfg.provider == .responses and eql(u8, cfg.model, model) and
        eql(u8, std.mem.trimEnd(u8, cfg.base_url, "/"), std.mem.trimEnd(u8, base, "/"));
}

fn parseObject(a: Allocator, raw: []const u8) !Map {
    const value = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
    if (value != .object) return error.InvalidHistoryItem;
    return value.object;
}

pub fn writeInput(w: *std.Io.Writer, cfg: llm.Config, items: []const []const u8) !void {
    try w.writeByte('[');
    var comma = false;
    var i: usize = 0;
    // Reuse one arena across wrappers; resetting keeps its capacity instead
    // of mapping and unmapping heap pages for every history item.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    while (i < items.len) {
        _ = scratch.reset(.retain_capacity);
        const raw = items[i];
        i += 1;
        if (!isResponses(raw) and llm.isNativeHistory(raw)) continue;
        if (!isResponses(raw)) {
            if (comma) try w.writeByte(',');
            try w.writeAll(raw);
            comma = true;
            continue;
        }

        const a = scratch.allocator();
        const wrapper = try parseObject(a, raw);
        const native = parts(wrapper, "items");
        if (!compatible(cfg, wrapper) or native.len == 0) continue;
        const compacted = frames.getBoolField(wrapper, "compaction") orelse false;
        var text: Text = .{};
        for (native) |item| {
            if (item != .object) return error.InvalidHistoryItem;
            if (comma) try w.writeByte(',');
            try std.json.Stringify.value(item, .{}, w);
            comma = true;
            if (!compacted and eql(u8, str(item.object, "type"), "message"))
                try text.append(a, item.object, try messageText(a, item.object));
        }
        if (i == items.len) continue;
        if (compacted) {
            if (eql(u8, str(try parseObject(a, items[i]), "role"), "user")) i += 1;
            continue;
        }
        if (text.portable().len > 0) {
            const next = try parseObject(a, items[i]);
            if (eql(u8, str(next, "role"), "assistant") and eql(u8, str(next, "content"), text.portable())) i += 1;
        }
        // Calls are recorded together, before any results or injected notices.
        for (native) |item| {
            if (i == items.len) break;
            if (!eql(u8, str(item.object, "type"), "function_call")) continue;
            const next = try parseObject(a, items[i]);
            if (!eql(u8, str(next, "type"), "function_call") or !eql(u8, str(next, "call_id"), str(item.object, "call_id"))) break;
            i += 1;
        }
    }
    try w.writeByte(']');
}

const Kind = enum { message, reasoning, function_call, web_search_call };
const Slot = struct {
    kind: Kind,
    index: usize,
    id: []const u8,
    item: Map = .empty,
    delta: std.ArrayList(u8) = .empty,
    done: bool = false,

    fn less(_: void, lhs: Slot, rhs: Slot) bool {
        return lhs.index < rhs.index;
    }
};

/// One slot per output item, even when added, done and completed all carry it.
/// The arena owns snapshots and delta buffers only until finish returns.
pub const Output = struct {
    arena: std.heap.ArenaAllocator,
    slots: std.ArrayList(Slot) = .empty,

    pub fn init(a: Allocator) Output {
        return .{ .arena = .init(a) };
    }

    fn slot(self: *Output, kind: Kind, index: ?usize, id: []const u8, call: []const u8) !*Slot {
        const a = self.arena.allocator();
        for (self.slots.items) |*s| {
            if (s.kind != kind) continue;
            // Prefer stable identities over the arrival order inferred when
            // a gateway omits output_index from its incremental events.
            const known_call = str(s.item, "call_id");
            const matches = if (call.len > 0 and known_call.len > 0)
                eql(u8, known_call, call)
            else if (id.len > 0 and s.id.len > 0)
                eql(u8, s.id, id)
            else if (index) |n|
                s.index == n
            else
                !s.done;
            if (!matches) continue;
            if (s.id.len == 0) s.id = try a.dupe(u8, id);
            if (index) |n| s.index = n;
            return s;
        }
        const s = try self.slots.addOne(a);
        s.* = .{ .kind = kind, .index = index orelse self.slots.items.len - 1, .id = try a.dupe(u8, id) };
        return s;
    }

    fn outputIndex(event: Map) ?usize {
        return std.math.cast(usize, frames.getIntField(event, "output_index") orelse return null);
    }

    pub fn delta(self: *Output, obj: Map, kind: Kind, key: []const u8, replace: bool) !void {
        const s = try self.slot(kind, outputIndex(obj), str(obj, "item_id"), str(obj, "call_id"));
        const a = self.arena.allocator();
        if (frames.getStringField(obj, "phase")) |phase| {
            try s.item.put(a, "phase", .{ .string = try a.dupe(u8, phase) });
        }
        if (replace) s.delta.clearRetainingCapacity();
        try s.delta.appendSlice(a, str(obj, key));
    }

    pub fn snapshot(self: *Output, data: []const u8, completed: bool, done: bool) !void {
        const obj = (try std.json.parseFromSliceLeaky(Value, self.arena.allocator(), data, .{ .allocate = .alloc_always })).object;
        if (completed) {
            const response = frames.getObjectField(obj, "response") orelse return;
            // Some gateways omit item_id/output_index from every text delta.
            // A completed message supersedes that anonymous aggregate.
            for (parts(response, "output")) |item| {
                if (item != .object or !eql(u8, str(item.object, "type"), "message") or parts(item.object, "content").len == 0) continue;
                for (self.slots.items) |*s| {
                    if (s.kind == .message and s.id.len == 0 and s.item.count() == 0) s.delta.clearRetainingCapacity();
                }
                break;
            }
            for (parts(response, "output"), 0..) |item, index| {
                if (item == .object) try self.merge(item.object, index, true);
            }
        } else if (frames.getObjectField(obj, "item")) |item| try self.merge(item, outputIndex(obj), done);
    }

    fn merge(self: *Output, item: Map, index: ?usize, done: bool) !void {
        const kind = std.meta.stringToEnum(Kind, str(item, "type")) orelse return;
        const s = try self.slot(kind, index, str(item, "id"), str(item, "call_id"));
        s.done = done;
        var fields = item.iterator();
        while (fields.next()) |field| {
            if (field.value_ptr.* == .null) continue;
            try s.item.put(self.arena.allocator(), field.key_ptr.*, field.value_ptr.*);
        }
    }

    pub fn finish(self: *Output, allocator: Allocator, cfg: llm.Config, result: *llm.TurnResult) !void {
        const a = self.arena.allocator();
        var native: std.ArrayList(Value) = .empty;
        var text: Text = .{};
        var summary: std.ArrayList(u8) = .empty;
        std.mem.sort(Slot, self.slots.items, {}, Slot.less);
        for (self.slots.items) |*s| {
            const item = &s.item;
            if (eql(u8, str(item.*, "status"), "in_progress")) try item.put(a, "status", .{ .string = "completed" });
            switch (s.kind) {
                .message => {
                    if (eql(u8, str(item.*, "status"), "incomplete")) return error.IncompleteMessage;
                    const full = try messageText(a, item.*);
                    const content = if (full.len != 0) full else s.delta.items;
                    try text.append(a, item.*, content);
                    if (content.len == 0) continue;
                    // A plain text-only gateway needs just the portable message.
                    if (item.count() == 0 and self.slots.items.len == 1) continue;
                    if (full.len == 0) {
                        var part: Value = .{ .object = .empty };
                        try part.object.put(a, "type", .{ .string = "output_text" });
                        try part.object.put(a, "text", .{ .string = content });
                        try part.object.put(a, "annotations", .{ .array = std.json.Array.init(a) });
                        var body: Value = .{ .array = std.json.Array.init(a) };
                        try body.array.append(part);
                        try item.put(a, "content", body);
                    }
                    try item.put(a, "role", .{ .string = "assistant" });
                    try item.put(a, "type", .{ .string = "message" });
                },
                .function_call => {
                    result.tool_activity = true;
                    if (eql(u8, str(item.*, "status"), "incomplete")) return error.IncompleteToolCall;
                    const name = str(item.*, "name");
                    if (name.len == 0) continue;
                    const id = frames.getStringField(item.*, "call_id") orelse s.id;
                    const full = str(item.*, "arguments");
                    const args = if (full.len != 0) full else s.delta.items;
                    try item.put(a, "arguments", .{ .string = args });
                    try item.put(a, "call_id", .{ .string = id });
                    const call_id = try allocator.dupe(u8, id);
                    errdefer allocator.free(call_id);
                    const call_name = try allocator.dupe(u8, name);
                    errdefer allocator.free(call_name);
                    const arguments = try allocator.dupe(u8, args);
                    errdefer allocator.free(arguments);
                    try result.calls.append(allocator, .{ .call_id = call_id, .name = call_name, .arguments = arguments });
                },
                .reasoning => {
                    if (result.reasoning.len == 0) {
                        for (parts(item.*, if (item.contains("summary")) "summary" else "content")) |part| {
                            if (part != .object) continue;
                            const t = str(part.object, "text");
                            if (t.len == 0) continue;
                            if (summary.items.len != 0) try summary.appendSlice(a, "\n\n");
                            try summary.appendSlice(a, t);
                        }
                    }
                    if (str(item.*, "encrypted_content").len == 0) continue;
                },
                .web_search_call => {
                    result.tool_activity = true;
                    if (!s.done) continue;
                },
            }
            try native.append(a, .{ .object = item.* });
        }
        if (summary.items.len != 0) result.reasoning = try allocator.dupe(u8, summary.items);
        result.text = try allocator.dupe(u8, text.portable());
        result.commentary_only = text.commentaryOnly();
        if (native.items.len != 0) result.native_history = try std.json.Stringify.valueAlloc(allocator, .{
            .type = marker,
            .model = cfg.model,
            .base_url = cfg.base_url,
            .items = native.items,
        }, .{});
    }
};
