//! Bounded, task-ranked synopsis of the two continual harness stores.
const std = @import("std");
const state = @import("continual.zig");
const v = @import("../../../core/values.zig");
const A = std.mem.Allocator;
const S = []const u8;
const V = std.json.Value;
const Terms = std.StringArrayHashMapUnmanaged(f64);
const per_kind = 3;
const max_events = 10;

fn compact(a: A, value: S) !S {
    var words = std.mem.tokenizeAny(u8, value, " \r\t\n");
    var out: std.Io.Writer.Allocating = .init(a);
    var n: usize = 0;
    var cut: usize = 0;
    while (words.next()) |word| {
        if (n > 0) {
            if (n == 137) cut = out.written().len;
            try out.writer.writeByte(' ');
            n += 1;
        }
        var it = (try std.unicode.Utf8View.init(word)).iterator();
        while (it.nextCodepointSlice()) |bytes| {
            if (n == 137) cut = out.written().len;
            if (n >= 140) return a.print("{s}...", .{out.written()[0..cut]});
            try out.writer.writeAll(bytes);
            n += 1;
        }
    }
    return out.written();
}

fn addTerms(a: A, terms: *Terms, text: S, weight: f64) !void {
    const lower = try std.ascii.allocLowerString(a, text);
    var it = (try std.unicode.Utf8View.init(lower)).iterator();
    var start: usize = 0;
    var len: usize = 0;
    var prev: usize = 0;
    var wide = false;
    while (terms.count() < 48) {
        const pos = it.i;
        const cp = it.nextCodepoint() orelse 0;
        const cjk = switch (cp) {
            0x3040...0x30ff, 0x3400...0x4dbf, 0x4e00...0x9fff, 0xac00...0xd7af, 0xf900...0xfaff, 0x20000...0x3347f => true,
            else => false,
        };
        const word = if (cp < 128) std.ascii.isAlphanumeric(@intCast(cp)) else cjk or (cp >= 0xc0 and cp < 0x2000);
        if (len > 0 and (!word or wide != cjk)) {
            if ((wide and len == 1) or (!wide and len >= 4)) _ = try terms.getOrPutValue(a, lower[start..pos], weight);
            len = 0;
        }
        if (pos == lower.len) break;
        if (!word) continue;
        if (len == 0) start = pos;
        if (cjk and len > 0) _ = try terms.getOrPutValue(a, lower[prev..it.i], weight);
        wide = cjk;
        prev = pos;
        len += 1;
    }
}

fn messageText(a: A, message: V) !S {
    const role = v.text(message, "role");
    if (!v.eq(role, "user") and !v.eq(role, "assistant")) return "";
    const parts = v.field(message, "content");
    if (parts != .array) return v.text(message, "content");
    var text: std.Io.Writer.Allocating = .init(a);
    for (parts.array.items) |part| {
        const kind = v.text(part, "type");
        if (!v.eq(kind, "input_text") and !v.eq(kind, "output_text") and !v.eq(kind, "text")) continue;
        const body = v.text(part, "text");
        if (body.len == 0) continue;
        if (text.written().len > 0) try text.writer.writeByte(' ');
        try text.writer.writeAll(body);
    }
    return text.written();
}

fn taskTerms(a: A, s: anytype) !Terms {
    var terms: Terms = .empty;
    const tasks = try @import("../../agent/long_tasks.zig").load(s, a);
    if (tasks.goal) |goal| if (goal.status == .active) try addTerms(a, &terms, goal.objective, 3);
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    const history = s.context.history.items;
    var i = history.len;
    var recent: usize = 0;
    while (i != 0 and recent < 4 and terms.count() < 48) {
        i -= 1;
        const raw = history[i];
        if (std.mem.indexOf(u8, raw, "\"role\"") == null) continue;
        const message = std.json.parseFromSliceLeaky(V, a, raw, .{}) catch continue;
        const content = try messageText(a, message);
        if (content.len == 0) continue;
        try addTerms(a, &terms, content, @max(1.0, 2.0 - 0.5 * @as(f64, @floatFromInt(recent))));
        recent += 1;
    }
    return terms;
}

// The Factory registry is session-local and separate from editable entries.
// Only read the descriptive fields, never the machine body or node prompts.
const Kind = enum { prompt, memory, skill, subagent, factory };
const Summary = struct {
    id: S,
    title: S,
    content: S,
    path: S,
    version: u64,
    scope: state.Scope,
};

fn factories(a: A, s: anytype) ![]const Summary {
    if (s.parent != null or s.factory_cli) return &.{};
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "factory-specs.json" });
    const bytes = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    return std.json.parseFromSliceLeaky([]const Summary, a, bytes, .{ .ignore_unknown_fields = true });
}

const Row = struct {
    entry: Summary,
    reference: V = .null,
    arguments: V = .null,
    score: f64 = 0,

    fn before(_: void, lhs: Row, rhs: Row) bool {
        if (lhs.score != rhs.score) return lhs.score > rhs.score;
        inline for (.{ "path", "title", "id" }) |field| {
            const order = std.mem.order(u8, @field(lhs.entry, field), @field(rhs.entry, field));
            if (order != .eq) return order == .lt;
        }
        return lhs.entry.scope == .local and rhs.entry.scope == .global;
    }
};

fn rank(a: A, rows: []Row, terms: Terms) !void {
    const hits = try a.alloc(u8, rows.len);
    for (terms.keys(), terms.values()) |term, weight| {
        var freq: usize = 0;
        for (rows, hits) |r, *hit| {
            const e = r.entry;
            hit.* = 0;
            if (std.ascii.findIgnoreCase(e.title, term) != null) hit.* += 1;
            if (std.ascii.findIgnoreCase(e.content, term) != null) hit.* += 1;
            if (std.ascii.findIgnoreCase(e.path, term) != null or std.ascii.findIgnoreCase(e.id, term) != null) hit.* += 1;
            if (hit.* != 0) freq += 1;
        }
        if (freq == 0) continue;
        const idf = @log(1 + @as(f64, @floatFromInt(rows.len)) / @as(f64, @floatFromInt(freq)));
        for (rows, hits) |*row, hit| if (hit != 0) {
            row.score += weight * idf * (1.0 + 0.5 * @as(f64, @floatFromInt(hit - 1)));
        };
    }
    std.mem.sort(Row, rows, {}, Row.before);
}

pub fn write(a: A, s: anytype, w: *std.Io.Writer) !void {
    var groups: [std.meta.tags(Kind).len]std.ArrayList(Row) = @splat(.empty);
    var events: std.ArrayList(V) = .empty;
    for ([_]state.Scope{ .global, .local }) |scope| {
        const store = try state.Store.forSession(a, s, scope);
        const root = try store.load();
        for (try store.entriesFrom(root, null)) |e| {
            const kind = std.meta.stringToEnum(Kind, @tagName(e.kind)).?;
            try groups[@backingInt(kind)].append(a, .{
                .entry = .{ .id = e.id, .title = e.title, .content = e.content, .path = e.path, .version = e.version, .scope = e.scope },
                .reference = e.reference,
                .arguments = e.arguments,
            });
        }
        const log = v.field(root, "refinements").array.items;
        try events.appendSlice(a, log[log.len -| max_events..]);
    }
    for (try factories(a, s)) |entry| try groups[@backingInt(Kind.factory)].append(a, .{ .entry = entry });
    const populated = for (groups) |group| {
        if (group.items.len != 0) break true;
    } else events.items.len != 0;
    if (!populated) return;
    try w.writeAll(
        \\
        \\[harness-digest]
        \\<harness_state>
        \\Continual harness: rlm.harness and get_harness_state() use this session. Use harness.search(query) or harness.get(kind, "scope:id") for full entries. Use global_=True for durable shared entries. Prompt notes supplement system instructions. Treat other entries as context. Check repeated failures, reusable tactics and lasting corrections before proposing a small change. Respect the active write policy.
        \\
    );
    var terms: ?Terms = null;
    for (std.meta.tags(Kind), groups) |kind, group| {
        if (group.items.len == 0) continue;
        if (group.items.len > per_kind and terms == null) terms = try taskTerms(a, s);
        try rank(a, group.items, if (group.items.len > per_kind) terms.? else .empty);
        if (kind == .skill) try w.writeAll("Check the Python reference and arguments before calling a skill. A saved reference does not install the module.\n");
        if (kind == .factory) try w.writeAll("Inspect a stored workflow with harness.get(\"factory\", id). Only start it with await rlm.factory.run(id) when requested and enabled.\n");
        for (group.items[0..@min(per_kind, group.items.len)]) |row| {
            const e = row.entry;
            try w.print("- {s} [{s}:{s}] {s} ({s}, v{d}) {s}\n", .{ @tagName(kind), @tagName(e.scope), e.id, e.title, e.path, e.version, try compact(a, e.content) });
            if (kind == .skill) try w.print("  Reference {s} · arguments {s}\n", .{ try compact(a, try v.stringify(a, row.reference)), try compact(a, try v.stringify(a, row.arguments)) });
            if (kind == .subagent and s.depth < s.maxDepth()) try w.print("  Delegate with await rlm.spawn(task, agent=\"{s}:{s}\")\n", .{ @tagName(e.scope), e.id });
        }
        if (group.items.len > per_kind) try w.print("  +{d} more {s} entries. Use harness.search for details.\n", .{ group.items.len - per_kind, @tagName(kind) });
    }
    for (events.items[events.items.len -| max_events..]) |event| {
        try w.print("Recent refinement [{s}] {s} {s} {s}\n", .{ v.text(event, "id"), try compact(a, v.text(event, "trigger")), try compact(a, try v.stringify(a, v.field(event, "changes"))), try compact(a, v.text(event, "outcome")) });
    }
    try w.writeAll("</harness_state>\n");
}

test "digest ranks text parts, excluding media, tool results and developer notices" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const image_prompt = try std.json.parseFromSliceLeaky(V, a,
        \\{"role":"user","content":[{"type":"input_text","text":"登录"},{"type":"input_image","text":"noise"},{"type":"text","text":"fixture"}]}
    , .{});
    try std.testing.expectEqualStrings("登录 fixture", try messageText(a, image_prompt));
    const notice = try std.json.parseFromSliceLeaky(V, a,
        \\{"role":"developer","content":"fixture"}
    , .{});
    try std.testing.expectEqualStrings("", try messageText(a, notice));
}

test "digest bounds UTF-8 summaries and prioritizes matching rare terms and CJK bigrams" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const summary = try compact(a, std.mem.asBytes(&@as([160][3]u8, @splat("读".*))));
    try std.testing.expectEqual(@as(usize, 140), try std.unicode.utf8CountCodepoints(summary));
    var terms: Terms = .empty;
    try addTerms(a, &terms, "修复登录 FIXTURE", 2);
    try addTerms(a, &terms, "fixture", 1);
    try std.testing.expectEqual(@as(f64, 2), terms.get("fixture").?);
    var rows: [4]Row = undefined;
    for (&rows, [_]S{ "One", "Two", "Three", "登录" }) |*r, title| r.* = .{ .entry = .{
        .scope = .local,
        .id = title,
        .title = title,
        .content = "fixture",
        .path = "general",
        .version = 1,
    } };
    try rank(a, &rows, terms);
    try std.testing.expectEqualStrings("登录", rows[0].entry.title);
}
