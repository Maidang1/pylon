//! Prime's Mistral dialect of Chat Completions.
const std = @import("std");
const llm = @import("responses.zig");
const frames = @import("../../core/protocol/frames.zig");
const Allocator = std.mem.Allocator;
const S = []const u8;
const eql = std.mem.eql;

pub const marker = "pylon_mistral_content";

pub fn isNativeHistory(item: S) bool {
    return std.mem.startsWith(u8, item, "{\"type\":\"" ++ marker ++ "\"");
}

pub fn matches(cfg: llm.Config) bool {
    if (std.ascii.eqlIgnoreCase(cfg.profile orelse "", "mistral")) return true;
    const uri = std.Uri.parse(cfg.base_url) catch return false;
    var buf: [255]u8 = undefined;
    const host = (uri.host orelse return false).toRaw(&buf) catch return false;
    return std.ascii.eqlIgnoreCase(host, "mistral.ai") or std.ascii.endsWithIgnoreCase(host, ".mistral.ai");
}

// pa-ai/utils_inner/hash.rs uses JavaScript UTF-16 code units, wrapping
// Math.imul and two consecutive (un-padded) lower-case base-36 words.
fn shortHash(a: Allocator, input: S) !S {
    var h1: u32 = 0xdeadbeef;
    var h2: u32 = 0x41c6ce57;
    const units = try std.unicode.utf8ToUtf16LeAlloc(a, input);
    defer a.free(units);
    for (units) |unit| {
        const c = std.mem.littleToNative(u16, unit);
        h1 = (h1 ^ c) *% 2_654_435_761;
        h2 = (h2 ^ c) *% 1_597_334_677;
    }
    h1 = ((h1 ^ (h1 >> 16)) *% 2_246_822_507) ^ ((h2 ^ (h2 >> 13)) *% 3_266_489_909);
    h2 = ((h2 ^ (h2 >> 16)) *% 2_246_822_507) ^ ((h1 ^ (h1 >> 13)) *% 3_266_489_909);
    var buf: [14]u8 = undefined;
    const n = std.fmt.printInt(&buf, h2, 36, .lower, .{});
    const m = std.fmt.printInt(buf[n..], h1, 36, .lower, .{});
    return a.dupe(u8, buf[0 .. n + m]);
}

// All intermediate strings and both maps live in the request arena.
fn derive(a: Allocator, id: S, attempt: usize) !S {
    var clean: std.ArrayList(u8) = .empty;
    for (id) |c| if (std.ascii.isAlphanumeric(c)) {
        try clean.append(a, c);
    };
    if (attempt == 0 and clean.items.len == 9) return clean.items;
    const base = if (clean.items.len > 0) clean.items else id;
    const seed = if (attempt == 0) base else try a.print("{s}:{d}", .{ base, attempt });
    const hash = try shortHash(a, seed);
    return hash[0..@min(hash.len, 9)];
}

pub fn fallbackId(a: Allocator, index: u64) !S {
    return derive(a, try a.print("toolcall:{d}", .{index}), 0);
}

pub const Ids = struct {
    mapped: std.StringHashMapUnmanaged(S) = .empty,
    used: std.StringHashMapUnmanaged(void) = .empty,

    pub fn normalize(self: *Ids, a: Allocator, id: S) !S {
        if (self.mapped.get(id)) |wire| return wire;
        var attempt: usize = 0;
        while (true) : (attempt += 1) {
            const wire = try derive(a, id, attempt);
            if ((try self.used.getOrPut(a, wire)).found_existing) continue;
            try self.mapped.put(a, id, wire);
            return wire;
        }
    }
};

pub fn supportsImages(model: S) bool {
    // The native Mistral entry in Prime's generated catalog is text-only.
    return !std.mem.startsWith(u8, model, "codestral-");
}

pub fn usesEffort(model: S) bool {
    return eql(u8, model, "mistral-small-2603") or eql(u8, model, "mistral-small-latest") or eql(u8, model, "mistral-medium-3.5");
}

pub fn reasoning(cfg: llm.Config) bool {
    const level = cfg.reasoning_effort;
    return (usesEffort(cfg.model) or std.mem.startsWith(u8, cfg.model, "magistral-")) and
        !eql(u8, level, "default") and !eql(u8, level, "off") and !eql(u8, level, "none");
}

pub const video = "(video omitted: this provider does not support video input)";
pub const omitted_image = "(image omitted: model does not support images)";

pub fn toolText(a: Allocator, raw: S, images: bool, supported: bool, failed: bool) !S {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const prefix: S = if (failed) "[tool error] " else "";
    if (trimmed.len != 0) {
        const suffix: S = if (images and !supported) "\n[tool image omitted: model does not support images]" else "";
        if (prefix.len == 0 and suffix.len == 0) return trimmed;
        return std.mem.concat(a, u8, &.{ prefix, trimmed, suffix });
    }
    const empty: S = if (!images) "(no tool output)" else if (supported) "(see attached image)" else omitted_image;
    return std.mem.concat(a, u8, &.{ prefix, empty });
}

pub fn compatible(cfg: llm.Config, obj: std.json.ObjectMap) bool {
    const get = frames.getStringField;
    return eql(u8, cfg.model, get(obj, "model") orelse return false) and
        eql(u8, cfg.profile orelse "", get(obj, "profile") orelse "") and
        eql(u8, std.mem.trimEnd(u8, cfg.base_url, "/"), get(obj, "base_url") orelse return false);
}

// Ranges point into the shared Chat accumulators. SSE events are freed as
// soon as their deltas have been emitted, so no borrowed event text survives.
pub const Blocks = struct {
    const Range = struct { thinking: bool, start: usize, end: usize };
    ranges: std.ArrayList(Range) = .empty,
    boundary: bool = false,

    pub fn record(self: *Blocks, a: Allocator, thinking: bool, start: usize, end: usize) !void {
        if (!self.boundary and self.ranges.items.len > 0) {
            const last = &self.ranges.items[self.ranges.items.len - 1];
            if (last.thinking == thinking) {
                last.end = end;
                return;
            }
        }
        self.boundary = false;
        try self.ranges.append(a, .{ .thinking = thinking, .start = start, .end = end });
    }

    pub fn snapshot(self: *const Blocks, a: Allocator, allocator: Allocator, cfg: llm.Config, out: *const llm.TurnResult) !?[]u8 {
        const calls = out.calls.items;
        if (calls.len == 0 and out.reasoning.len == 0 and self.ranges.items.len <= 1) return null;
        const Text = struct { type: S = "text", text: S };
        const Part = struct { type: S, text: ?S = null, thinking: ?[1]Text = null };
        var content: std.ArrayList(Part) = .empty;
        for (self.ranges.items) |range| {
            const bytes = (if (range.thinking) out.reasoning else out.text)[range.start..range.end];
            if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) continue;
            try content.append(a, if (range.thinking)
                .{ .type = "thinking", .thinking = .{.{ .text = bytes }} }
            else
                .{ .type = "text", .text = bytes });
        }
        if (content.items.len == 0 and calls.len == 0) return null;
        // Prime normalizes only foreign calls. Keep their origin even on
        // tool-only turns, while arguments stay in the portable journal.
        const ids = try a.alloc(S, calls.len);
        for (calls, ids) |call, *id| id.* = call.call_id;
        return try std.json.Stringify.valueAlloc(allocator, .{
            .type = marker,
            .model = cfg.model,
            .profile = cfg.profile,
            .base_url = std.mem.trimEnd(u8, cfg.base_url, "/"),
            .content = content.items,
            .text = out.text,
            .call_ids = ids,
        }, .{ .emit_null_optional_fields = false });
    }
};

test "Mistral UTF-16 short hash and collision retry match Prime" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const check = std.testing.expectEqualStrings;
    try check("k4n83c7h0j2b", try shortHash(a, ""));
    try check("y0biex7f9bbh", try shortHash(a, "abc"));
    try check("9b5zes1cwdux1", try shortHash(a, "call_123|item_456"));
    try check("1nlso9v7di2pi", try shortHash(a, "toolcall:0"));
    try check("toolcall0", try fallbackId(a, 0));
    var ids: Ids = .{};
    try check("plyjf0gtc", try ids.normalize(a, "call_123|item_456"));
    try check("1mlkc4rh8", try ids.normalize(a, "⚡🧮"));
    try check("abcdefghi", try ids.normalize(a, "abc-defghi"));
    try check("mlj703uel", try ids.normalize(a, "abcdefghi"));
    try check("abcdefghi", try ids.normalize(a, "abc-defghi"));
    try check("mlj703uel", try ids.normalize(a, "abcdefghi"));
}
