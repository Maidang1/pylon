//! Read-only conversation exchange. All temporary objects belong to the
//! caller's operation arena. Only the selected branch becomes model history.
const std = @import("std");
const archive = @import("archive.zig");
const fs = @import("../../core/fs.zig");
const v = @import("../../core/values.zig");
const eq = v.eq;
const field = v.field;
const text = v.text;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const S = []const u8;
const Rows = std.ArrayList(archive.Row);

pub fn read(a: Allocator, io: std.Io, path: []const u8) !archive.Document {
    return readBranch(a, io, path, null);
}

pub fn readBranch(a: Allocator, io: std.Io, path: S, branch_id: ?S) !archive.Document {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown")) {
        if (branch_id != null) return error.ExpectedPrimeV2OrV3;
        return archive.readMarkdown(a, raw, std.fs.path.stem(path));
    }
    return decodeBranch(a, raw, branch_id);
}

/// Offline CLI export, deliberately independent of a daemon or model.
pub fn exportFile(a: Allocator, io: std.Io, path: []const u8, output: []const u8) !void {
    const doc = try read(a, io, path);
    const ext = std.fs.path.extension(output);
    const bytes = if (std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown"))
        try archive.markdown(a, doc)
    else if (std.ascii.eqlIgnoreCase(ext, ".jsonl"))
        try archive.encode(a, doc)
    else
        try archive.html(a, doc);
    try fs.atomicCreateFile(a, io, output, bytes, .fromMode(0o600));
}

fn parse(a: Allocator, line: []const u8) !Value {
    const value = try std.json.parseFromSliceLeaky(Value, a, line, .{});
    if (value != .object) return error.InvalidSessionEntry;
    return value;
}

fn key(a: Allocator, id: Value, native: bool) ![]const u8 {
    if (native) {
        if (id != .integer or id.integer <= 0) return error.InvalidJournalId;
        return a.print("{d}", .{id.integer});
    }
    if (id != .string or id.string.len == 0) return error.InvalidPrimeEntryId;
    return id.string;
}

const Entry = struct {
    value: Value,
    parent: ?usize,
    has_child: bool = false,
};
pub const Label = struct { target_id: S, label: S, timestamp: S };
const Labels = std.StringHashMap(Label);
const Tree = struct {
    title: S,
    native: bool,
    high_water: u64,
    entries: []Entry,
    ids: std.StringHashMap(usize),
    labels: Labels,
    leaf: ?usize,
};

fn parseTree(a: Allocator, raw: S, prime_only: bool) !?Tree {
    var lines = std.mem.tokenizeAny(u8, std.mem.trimStart(u8, raw, " \t\r\n"), "\r\n");
    const header = try parse(a, lines.next() orelse return error.EmptyArchive);
    if (eq(text(header, "format"), "pylon-session")) {
        if (prime_only) return error.ExpectedPrimeV2OrV3;
        return null;
    }
    if (!eq(text(header, "type"), "session") or text(header, "id").len == 0) return error.UnsupportedArchive;
    const native = field(header, "workspace") == .string and field(header, "created_at_ms") == .integer;
    if (!native and field(header, "cwd") != .string) return error.InvalidPrimeHeader;
    const version = if (header.object.contains("version")) v.integer(header, "version") else 1;
    if (!native and (version < 1 or version > 3)) return error.UnsupportedPrimeVersion;
    const linear = !native and version == 1;
    if (prime_only and (native or linear)) return error.ExpectedPrimeV2OrV3;
    var title = text(header, "id");
    var labels = Labels.init(a);
    var entries: std.ArrayList(Entry) = .empty;
    var ids = std.StringHashMap(usize).init(a);
    var high_water: u64 = 0;
    var leaf: ?usize = null;
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, " \t").len == 0) continue;
        const entry = try parse(a, line);
        const kind = text(entry, "type");
        if (kind.len == 0 or eq(kind, "session")) return error.InvalidSessionEntry;
        const parent_id = field(entry, if (native) "parent_id" else "parentId");
        const parent = if (linear) leaf else if (parent_id == .null) null else ids.get(try key(a, parent_id, native)) orelse return error.MissingSessionParent;
        if (!linear) {
            const id = field(entry, "id");
            const slot = try ids.getOrPut(try key(a, id, native));
            if (slot.found_existing) return error.DuplicateSessionEntry;
            slot.value_ptr.* = entries.items.len;
            if (native) high_water = @max(high_water, @as(u64, @intCast(id.integer)));
        }
        // A label may be written on a different branch from its target.
        // Keep its ID for parentId traversal but don't make it a separate tip.
        if (!native and !linear and eq(kind, "label")) {
            const target = text(entry, "targetId");
            const label = std.mem.trim(u8, text(entry, "label"), " \t\r\n");
            if (label.len == 0) {
                _ = labels.remove(target);
            } else {
                try labels.put(target, .{ .target_id = target, .label = label, .timestamp = text(entry, "timestamp") });
            }
        }
        if (eq(kind, "session_info")) {
            const name = std.mem.trim(u8, text(entry, if (native) "title" else "name"), " \r\n\t");
            if (name.len > 0) title = name;
        }
        leaf = entries.items.len;
        try entries.append(a, .{ .value = entry, .parent = parent });
    }
    return .{ .title = title, .native = native, .high_water = high_water, .entries = entries.items, .ids = ids, .labels = labels, .leaf = leaf };
}

fn decode(a: Allocator, raw: S) !archive.Document {
    return decodeBranch(a, raw, null);
}

fn decodeBranch(a: Allocator, raw: S, branch_id: ?S) !archive.Document {
    const tree = try parseTree(a, raw, branch_id != null) orelse return archive.decode(a, raw);
    var leaf = if (branch_id) |id| tree.ids.get(id) orelse return error.UnknownPrimeBranch else tree.leaf;
    var path: std.ArrayList(Value) = .empty;
    while (leaf) |i| {
        try path.append(a, tree.entries[i].value);
        leaf = tree.entries[i].parent;
    }
    std.mem.reverse(Value, path.items);
    if (tree.native) return archive.fromJournalPath(a, tree.title, tree.high_water, path.items);
    return prime(a, path.items, tree.title, tree.labels);
}

pub const Branch = struct { id: S, active: bool, preview: S, labels: []const Label };

fn skipLabels(entries: []const Entry, start: ?usize) ?usize {
    var current = start;
    while (current) |i| {
        if (!eq(text(entries[i].value, "type"), "label")) break;
        current = entries[i].parent;
    }
    return current;
}

fn previewText(entry: Value) S {
    const msg = field(entry, "message");
    const role = text(msg, "role");
    if (!eq(role, "user") and !eq(role, "assistant")) return text(entry, "summary");
    const body = field(msg, "content");
    if (body == .string) return body.string;
    if (body == .array) for (body.array.items) |block| {
        if (eq(text(block, "type"), "text")) return text(block, "text");
    };
    return "";
}

pub fn listBranches(a: Allocator, io: std.Io, path: S) ![]const Branch {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".jsonl")) return error.ExpectedPrimeV2OrV3;
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    return branches(a, raw);
}

fn markBranches(tree: Tree) ?usize {
    for (tree.entries) |entry| {
        if (eq(text(entry.value, "type"), "label")) continue;
        if (skipLabels(tree.entries, entry.parent)) |parent| tree.entries[parent].has_child = true;
    }
    return skipLabels(tree.entries, tree.leaf);
}

fn isBranch(entry: Entry, index: usize, active: ?usize) bool {
    return (!entry.has_child or index == active) and !eq(text(entry.value, "type"), "label");
}

fn branches(a: Allocator, raw: S) ![]const Branch {
    const tree = (try parseTree(a, raw, true)).?;
    const active = markBranches(tree);
    var result: std.ArrayList(Branch) = .empty;
    for (tree.entries, 0..) |tip, index| {
        if (!isBranch(tip, index, active)) continue;
        var labels: std.ArrayList(Label) = .empty;
        var preview: S = "";
        var current: ?usize = index;
        while (current) |i| {
            const entry = tree.entries[i];
            if (tree.labels.get(text(entry.value, "id"))) |label| try labels.append(a, label);
            if (preview.len == 0) preview = previewText(entry.value);
            current = entry.parent;
        }
        std.mem.reverse(Label, labels.items);
        try result.append(a, .{ .id = text(tip.value, "id"), .active = index == active, .preview = @import("journal.zig").utf8Prefix(preview, 120), .labels = labels.items });
    }
    return result.items;
}

pub fn readAllBranches(a: Allocator, io: std.Io, path: S) !archive.Document {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".jsonl")) return error.ExpectedPrimeV2OrV3;
    return primeTree(a, try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited));
}

/// A Prime entry can expand into several Pylon rows, or carry only metadata.
/// Keep both the source ancestry and the nearest mapped ancestor.
const Mapped = struct {
    rows: []const archive.Row,
    nearest: ?usize,
    boundary: bool = false,
    tip: bool = false,
    last_row: ?usize = null,
    retained: []const Value = &.{},
};

fn mappedParent(tree: Tree, nodes: []const Mapped, i: usize) ?usize {
    return if (tree.entries[i].parent) |p| nodes[p].nearest else null;
}

// Keep compactions at their original position. Moving one before its retained
// tail would change sibling paths that split inside that tail.
fn retainedItems(a: Allocator, tree: Tree, nodes: []const Mapped, index: usize) ![]const Value {
    const entry = tree.entries[index].value;
    const id = text(entry, "firstKeptEntryId");
    const legacy = v.integer(field(entry, "details"), "firstKeptEntryIndex");
    if (id.len == 0 and legacy <= 0) return &.{};
    const start = if (id.len != 0) tree.ids.get(id) orelse return error.InvalidCompaction else @as(usize, @intCast(legacy - 1));
    var result: std.ArrayList(Value) = .empty;
    var current = tree.entries[index].parent;
    while (current) |i| : (current = tree.entries[i].parent) {
        var rows = std.mem.reverseIterator(nodes[i].rows);
        while (rows.next()) |row| {
            if (row == .item) try result.append(a, row.item);
        }
        if (i == start) {
            std.mem.reverse(Value, result.items);
            return result.items;
        }
    }
    return error.InvalidCompaction;
}

fn primeTree(a: Allocator, raw: S) !archive.Document {
    const tree = (try parseTree(a, raw, true)).?;
    const active = markBranches(tree) orelse return error.NoImportableMessages;
    const nodes = try a.alloc(Mapped, tree.entries.len);
    for (tree.entries, 0..) |entry, i| {
        var source_rows: Rows = .empty;
        const parent = mappedParent(tree, nodes, i);
        if (eq(text(entry.value, "type"), "compaction")) {
            const summary = text(entry.value, "summary");
            if (summary.len == 0) return error.InvalidCompaction;
            try source_rows.append(a, .{ .compaction = summary });
        } else try appendPrimeEntry(a, &source_rows, entry.value);
        const rows = source_rows.items;
        nodes[i] = .{ .rows = rows, .nearest = if (rows.len == 0) parent else i };
        if (rows.len != 0 and rows[0] == .compaction) nodes[i].retained = try retainedItems(a, tree, nodes, i);
        if (rows.len != 0 and rows[0] == .turn) {
            if (parent) |p| nodes[p].boundary = true;
        }
        if (isBranch(entry, i, active)) {
            const tip = nodes[i].nearest orelse return error.UnmappablePrimeBranch;
            if (nodes[tip].tip) return error.IndistinguishablePrimeBranches;
            nodes[tip].tip = true;
            nodes[tip].boundary = true;
        }
    }

    // tree.leafAt reads a contiguous turn and its descendants. Share completed
    // turns, but materialize a separate copy of a split turn for each answer.
    var rows: Rows = .empty;
    var parents: std.ArrayList(?usize) = .empty;
    var labels: std.ArrayList(archive.RowLabel) = .empty;
    var retained: std.AutoHashMapUnmanaged(usize, []const Value) = .empty;
    var segment: std.ArrayList(usize) = .empty;
    for (nodes, 0..) |*node, i| {
        if (!node.boundary) continue;
        segment.clearRetainingCapacity();
        var current: ?usize = i;
        while (current) |at| {
            try segment.append(a, at);
            current = mappedParent(tree, nodes, at);
            if (nodes[at].rows[0] == .turn) break;
        }
        var parent: ?usize = if (current) |p| nodes[p].last_row.? else null;
        if (node.tip and nodes[segment.getLast()].rows[0] != .turn) {
            // A standalone assistant/tool path still needs a switch target.
            // No user message is invented for the transcript or model.
            try parents.append(a, parent);
            parent = rows.items.len;
            try rows.append(a, .{ .turn = try a.print("Prime · {s}", .{text(tree.entries[i].value, "id")}) });
        }
        var it = std.mem.reverseIterator(segment.items);
        while (it.next()) |at| {
            const part = nodes[at];
            var label = tree.labels.get(text(tree.entries[at].value, "id"));
            for (part.rows) |row| {
                const offset = rows.items.len;
                if (label != null and (row == .turn or row == .event or row == .compaction)) {
                    try labels.append(a, .{ .row = offset, .label = label.?.label });
                    label = null;
                }
                if (part.retained.len != 0) try retained.put(a, offset, part.retained);
                try parents.append(a, parent);
                try rows.append(a, row);
                parent = offset;
            }
        }
        node.last_row = parent;
    }
    return .{
        .title = tree.title,
        .rows = rows.items,
        .labels = labels.items,
        .import_tree = .{ .parents = parents.items, .leaf = nodes[nodes[active].nearest.?].last_row.?, .retained = retained },
    };
}

fn appendPrimeEntry(a: Allocator, rows: *Rows, entry: Value) !void {
    const kind = text(entry, "type");
    if (eq(kind, "message")) {
        try message(a, rows, field(entry, "message"));
    } else if (eq(kind, "custom_message")) {
        try customMessage(a, rows, entry);
    } else if (eq(kind, "branch_summary")) {
        try archive.message(a, rows, .System, text(entry, "summary"));
    }
}

fn prime(a: Allocator, path: []const Value, title: S, labels: Labels) !archive.Document {
    var mapped: std.ArrayList(archive.RowLabel) = .empty;
    var rows: Rows = .empty;
    const offsets = try a.alloc(usize, path.len);
    for (path, 0..) |entry, i| {
        offsets[i] = rows.items.len;
        const kind = text(entry, "type");
        if (eq(kind, "compaction")) {
            const summary = text(entry, "summary");
            if (summary.len == 0) return error.InvalidCompaction;
            // Rebuild in Prime's model order: summary, retained tail, then new
            // messages. The earlier transcript remains available for replay.
            const kept = text(entry, "firstKeptEntryId");
            const legacy = v.integer(field(entry, "details"), "firstKeptEntryIndex");
            var at = rows.items.len;
            for (path[0..i], 0..) |prev, k| {
                if ((kept.len != 0 and eq(text(prev, "id"), kept)) or (legacy > 0 and legacy == k + 1)) {
                    at = offsets[k];
                    break;
                }
            }
            try rows.insert(a, at, .{ .compaction = summary });
            for (mapped.items) |*label| {
                if (label.row >= at) label.row += 1;
            }
            if (labels.get(text(entry, "id"))) |label| try mapped.append(a, .{ .row = at, .label = label.label });
            for (offsets[0 .. i + 1]) |*offset| {
                if (offset.* >= at) offset.* += 1;
            }
            continue;
        }
        try appendPrimeEntry(a, &rows, entry);
        if (labels.get(text(entry, "id"))) |label| {
            for (rows.items[offsets[i]..], offsets[i]..) |row, n| {
                if (row != .turn and row != .event) continue;
                try mapped.append(a, .{ .row = n, .label = label.label });
                break;
            }
        }
    }
    if (rows.items.len == 0) return error.NoImportableMessages;
    return .{ .title = title, .rows = rows.items, .labels = mapped.items };
}

fn message(a: Allocator, rows: *Rows, msg: Value) !void {
    const role = text(msg, "role");
    const body = field(msg, "content");
    if (eq(role, "user")) return content(a, rows, .User, body);
    if (eq(role, "assistant")) {
        try content(a, rows, .Assistant, body);
        const failure = text(msg, "errorMessage");
        if (failure.len > 0) try archive.message(a, rows, .System, failure);
    } else if (eq(role, "toolResult")) {
        const result = try blockText(a, body);
        const label = if (v.boolean(msg, "isError")) "error" else "result";
        try archive.message(a, rows, .Tool, try a.print("{s} {s} ({s})\n{s}", .{ text(msg, "toolName"), label, text(msg, "toolCallId"), result }));
    } else if (eq(role, "bashExecution")) {
        try archive.message(a, rows, .Tool, try a.print("$ {s}\n{s}", .{ text(msg, "command"), text(msg, "output") }));
    } else if (eq(role, "custom")) {
        try customMessage(a, rows, msg);
    } else if (eq(role, "hookMessage")) {
        try content(a, rows, .System, body);
    } else if (eq(role, "branchSummary") or eq(role, "compactionSummary")) {
        try archive.message(a, rows, .System, text(msg, "summary"));
    } else return error.UnsupportedPrimeMessageRole;
}

// A foreign digest or kernel status cannot describe this session. Keep the
// visible events for replay without flattening them into permanent user text.
fn customMessage(a: Allocator, rows: *Rows, msg: Value) !void {
    const kind = text(msg, "customType");
    if (eq(kind, "harness_digest") or eq(kind, "refinement_notice")) return;
    if (!eq(kind, "skill_problems") and !eq(kind, "python_skills_unavailable") and !eq(kind, "refinement_outcome"))
        return content(a, rows, .System, field(msg, "content"));
    const display = field(msg, "display");
    if (display == .bool and !display.bool) return;
    var payload: std.json.ObjectMap = .empty;
    try payload.put(a, "text", .{ .string = try blockText(a, field(msg, "content")) });
    try payload.put(a, "custom_type", .{ .string = kind });
    const details = field(msg, "details");
    if (eq(kind, "python_skills_unavailable") and field(details, "skills") == .array) try payload.put(a, "details", details);
    try rows.append(a, .{ .event = .{ .name = "system.notice", .payload = .{ .object = payload } } });
}

fn content(a: Allocator, rows: *Rows, role: archive.Role, body: Value) !void {
    const value = try blockText(a, body);
    if (value.len != 0) try archive.message(a, rows, role, value);
}

fn blockText(a: Allocator, body: Value) ![]const u8 {
    if (body == .string) return body.string;
    if (body != .array) return error.InvalidPrimeMessageContent;
    var out: std.Io.Writer.Allocating = .init(a);
    for (body.array.items) |block| {
        const kind = text(block, "type");
        if (eq(kind, "text")) {
            try out.writer.writeAll(text(block, "text"));
        } else if (eq(kind, "toolCall")) {
            try out.writer.print("\n[Tool call {s} ({s})] {f}\n", .{ text(block, "name"), text(block, "id"), std.json.fmt(field(block, "arguments"), .{}) });
        } else if (eq(kind, "image") or eq(kind, "video")) {
            try out.writer.print("[{s} omitted]", .{kind});
        }
    }
    return out.toOwnedSlice();
}

test "Prime JSONL follows parentId, retains compaction context and never executes tool blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try decode(a,
        \\{"type":"session","version":3,"id":"prime","timestamp":"2026-01-01T00:00:00.000Z","cwd":"/tmp"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"first"}}
        \\{"type":"message","id":"b","parentId":"a","message":{"role":"assistant","content":"other branch"}}
        \\{"type":"session_info","id":"title","parentId":"b","name":"Saved title"}
        \\{"type":"message","id":"c","parentId":"a","message":{"role":"user","content":[{"type":"text","text":"retained"},{"type":"image","data":"secret-image-bytes"}]}}
        \\{"type":"compaction","id":"d","parentId":"c","summary":"short summary","firstKeptEntryId":"c"}
        \\{"type":"message","id":"e","parentId":"d","message":{"role":"assistant","content":[{"type":"thinking","thinking":"hidden"},{"type":"toolCall","id":"t","name":"python_repl","arguments":{"code":"print(1)"}}]}}
        \\{"type":"message","id":"f","parentId":"e","message":{"role":"toolResult","toolCallId":"t","toolName":"python_repl","content":[{"type":"text","text":"tool output"}]}}
        \\{"type":"message","id":"g","parentId":"f","message":{"role":"assistant","content":[{"type":"text","text":"<script>reply"},{"type":"text","text":"!</script>"}]}}
    );
    try std.testing.expectEqualStrings("Saved title", doc.title);
    try std.testing.expectEqualStrings("short summary", doc.rows[3].compaction);
    try std.testing.expectEqualStrings("retained[image omitted]", doc.rows[4].turn);
    const html = try archive.html(a, try archive.decode(a, try archive.encode(a, doc)));
    for ([_][]const u8{ "first", "retained", "short summary", "print(1)", "tool output", "&lt;script&gt;reply!&lt;/script&gt;" }) |needle|
        try std.testing.expect(std.mem.indexOf(u8, html, needle) != null);
    for ([_][]const u8{ "secret-image-bytes", "other branch", "hidden", "<script>" }) |needle|
        try std.testing.expect(std.mem.indexOf(u8, html, needle) == null);
}

test "Prime JSONL handles linear v1, v2 hook messages and invalid branches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const linear = try decode(a,
        \\{"type":"session","id":"old","cwd":"/tmp"}
        \\{"type":"message","message":{"role":"user","content":"v1"}}
        \\{"type":"message","message":{"role":"assistant","content":"continued"}}
    );
    try std.testing.expectEqual(5, linear.rows.len);
    const v2 = try decode(a,
        \\{"type":"session","version":2,"id":"old","cwd":"/tmp"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"hookMessage","content":"hook text"}}
    );
    try std.testing.expectEqualStrings("system.notice", v2.rows[1].event.name);
    try std.testing.expectError(error.MissingSessionParent, decode(a,
        \\{"type":"session","version":3,"id":"abc","cwd":"/tmp"}
        \\{"type":"message","id":"a","parentId":"missing","message":{"role":"user","content":"orphan"}}
    ));
    try std.testing.expectError(error.UnsupportedPrimeVersion, decode(a,
        \\{"type":"session","version":10,"id":"abc","cwd":"/tmp"}
    ));
}

test "Pylon journal file presentation respects parent_id and skips private control rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc = try decode(a,
        \\{"type":"session","id":"local","workspace":"/tmp","created_at_ms":1}
        \\{"type":"turn","id":1,"parent_id":null,"label":"selected"}
        \\{"type":"event","id":2,"parent_id":1,"event":"user.message","payload":{"text":"selected"}}
        \\{"type":"event","id":3,"parent_id":2,"event":"user.message","payload":{"text":"discarded"}}
        \\{"type":"event","id":4,"parent_id":2,"event":"approval.request","payload":{"text":"private"}}
        \\{"type":"session_info","id":5,"parent_id":4,"title":"My journal"}
    );
    try std.testing.expectEqualStrings("My journal", doc.title);
    try std.testing.expectEqual(5, doc.sequence_high_water);
    try std.testing.expectEqual(2, doc.rows.len);
    try std.testing.expectEqualStrings("selected", text(doc.rows[1].event.payload, "text"));
}

test "Prime v2 label chains keep selectable tips and the exact default path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw =
        \\{"type":"session","version":2,"id":"old","cwd":"/tmp"}
        \\{"type":"message","id":"u","parentId":null,"message":{"role":"user","content":"root"}}
        \\{"type":"label","id":"l","parentId":"u","targetId":"u","label":"shared"}
        \\{"type":"message","id":"a","parentId":"l","message":{"role":"assistant","content":"left"}}
        \\{"type":"message","id":"b","parentId":"u","message":{"role":"assistant","content":"right"}}
        \\{"type":"label","id":"l2","parentId":"b","targetId":"a","label":"other"}
        \\{"type":"label","id":"l3","parentId":"l2","targetId":"u","label":null}
    ;
    const tips = try branches(a, raw);
    try std.testing.expectEqual(2, tips.len);
    try std.testing.expectEqualStrings("a", tips[0].id);
    try std.testing.expectEqualStrings("other", tips[0].labels[0].label);
    try std.testing.expect(tips[1].active);
    try std.testing.expectEqualStrings("b", tips[1].id);
    try std.testing.expectEqual(0, tips[1].labels.len);
    const active = try decode(a, raw);
    try std.testing.expectEqualStrings("right", text(active.rows[4].event.payload, "text"));
    const left = try decodeBranch(a, raw, "a");
    try std.testing.expectEqualStrings("left", text(left.rows[4].event.payload, "text"));
    try std.testing.expectEqual(4, left.labels[0].row);
    try std.testing.expectEqual(3, (try decodeBranch(a, raw, "u")).rows.len);
    try std.testing.expectError(error.UnknownPrimeBranch, decodeBranch(a, raw, "gone"));
    try std.testing.expectError(error.ExpectedPrimeV2OrV3, branches(a,
        \\{"type":"session","version":1,"id":"old","cwd":"/tmp"}
    ));
    try std.testing.expectError(error.ExpectedPrimeV2OrV3, decodeBranch(a,
        \\{"format":"pylon-session","version":2,"title":"copy","sequence_high_water":0}
    , "a"));
}
