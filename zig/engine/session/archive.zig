// Portable conversation records. Journal ids, filesystem checkpoints and live
// kernel state belong to one session and are assigned afresh when opening a copy.
const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const journal = @import("journal.zig");
const Session = @import("session.zig").Session;
const fs = @import("../../core/fs.zig");
const tree = @import("tree.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Event = struct { name: []const u8, payload: Value };
pub const CompactionWindow = struct { summary: []const u8, retained: []const Value = &.{} };
pub const Row = union(enum) { semantic: Value, turn: []const u8, item: Value, event: Event, compaction: []const u8, compaction_window: CompactionWindow, branch_summary: journal.BranchSummary };
const Header = struct {
    format: []const u8,
    version: u8,
    title: []const u8,
    sequence_high_water: ?u64 = null,
};
// Import metadata only. A row becomes one journal entry in openAs.
pub const RowLabel = struct { row: usize, label: []const u8 };
/// Offsets into rows, before assigning local journal IDs. Portable archives
/// remain linear. The final session_info row selects the imported path.
pub const ImportTree = struct {
    parents: []const ?usize,
    leaf: usize,
    retained: std.AutoHashMapUnmanaged(usize, []const Value),
};
const Attachment = struct { row: usize, seq: u64 };
const LocalFork = struct {
    source: *Session,
    attachments: std.ArrayList(Attachment) = .empty,
    rows: usize = 0,
};

pub const Document = struct {
    // Only local forks have a trusted source. Portable archives never supply
    // an artifact directory or a relationship to another session.
    local_fork: ?LocalFork = null,
    labels: []const RowLabel = &.{},
    import_tree: ?ImportTree = null,
    title: []const u8,
    rows: []const Row,
    sequence_high_water: u64 = 0,
};

fn line(w: *std.Io.Writer, value: anytype) !void {
    try std.json.Stringify.value(value, .{}, w);
    try w.writeByte('\n');
}

fn portableEvent(name: []const u8) bool {
    if (journal.isSpanEvent(name)) return true;
    for ([_][]const u8{
        "user.message",   "llm.text_done", "llm.reasoning_done", "system.notice",  "error",
        "ptc.exec_start", "ptc.exec_end",  "shell.exec_start",   "shell.exec_end", "mcp.call_start",
        "mcp.call_end",   "session.custom_message",
    }) |supported| if (std.mem.eql(u8, name, supported)) return true;
    return false;
}

const Capture = struct {
    a: Allocator,
    w: *std.Io.Writer,
    err: ?anyerror = null,
    fork: ?*LocalFork = null,

    fn visit(c: *Capture, seq: u64, kind: journal.Kind, obj: std.json.ObjectMap) void {
        if (c.err == null) c.write(seq, kind, obj) catch |err| {
            c.err = err;
        };
    }

    fn write(c: *Capture, seq: u64, kind: journal.Kind, obj: std.json.ObjectMap) !void {
        const row: Row = switch (kind) {
            .semantic => .{ .semantic = obj.get("record") orelse return },
            .item => .{ .item = obj.get("item") orelse return error.MissingItem },
            .turn => .{ .turn = frames.getStringField(obj, "label") orelse "" },
            .compaction => blk: {
                const summary = frames.getStringField(obj, "summary") orelse "";
                if (obj.get("retained")) |v| {
                    if (v == .array and v.array.items.len > 0) {
                        break :blk .{ .compaction_window = .{ .summary = summary, .retained = v.array.items } };
                    }
                }
                break :blk .{ .compaction = summary };
            },
            .branch_summary => .{ .branch_summary = try std.json.parseFromValueLeaky(journal.BranchSummary, c.a, .{ .object = obj }, .{ .ignore_unknown_fields = true }) },
            .event => blk: {
                const name = frames.getStringField(obj, "event") orelse return error.MissingEvent;
                if (!portableEvent(name)) return;
                const payload = obj.get("payload") orelse return error.MissingPayload;
                if (c.fork) |fork| {
                    if (@import("../../core/values.zig").integer(payload, "image_count") > 0)
                        try fork.attachments.append(c.a, .{ .row = fork.rows, .seq = seq });
                }
                break :blk .{ .event = .{ .name = name, .payload = payload } };
            },
            .undo, .redo => {
                const notice = frames.getStringField(obj, "notice") orelse return;
                if (c.fork) |fork| fork.rows += 2;
                try line(c.w, .{ .item = .{ .role = "developer", .content = notice } });
                return line(c.w, .{ .event = .{ .name = "system.notice", .payload = .{ .text = notice } } });
            },
            else => return,
        };
        if (c.fork) |fork| fork.rows += 1;
        try line(c.w, row);
    }
};

// The caller supplies an arena for the lifetime of this operation.
pub fn capture(a: Allocator, s: *Session, point: tree.Point, require_idle: bool) ![]const u8 {
    return capturePath(a, s, point, require_idle, null);
}

pub fn captureFork(a: Allocator, s: *Session, point: tree.Point, require_idle: bool) !Document {
    var fork = LocalFork{ .source = s };
    const raw = try capturePath(a, s, point, require_idle, &fork);
    return decodePath(a, raw, fork);
}

fn capturePath(a: Allocator, s: *Session, point: tree.Point, require_idle: bool, fork: ?*LocalFork) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    if (require_idle and s.turn.busy) return error.WaitForCurrentTurn;
    s.event_log.mutex.lockUncancelable(s.rt.io);
    defer s.event_log.mutex.unlock(s.rt.io);
    try line(&out.writer, Header{ .format = "pylon-session", .version = 2, .title = s.title, .sequence_high_water = s.event_log.seq });
    var set = try s.event_log.journal.pathSetFrom(a, try tree.leafAt(&s.event_log.journal, point));
    var c = Capture{ .a = a, .w = &out.writer, .fork = fork };
    try s.event_log.journal.forEachIn(&set, &c, Capture.visit);
    if (c.err) |err| return err;
    return out.toOwnedSlice();
}

pub fn decode(a: Allocator, raw: []const u8) !Document {
    return decodePath(a, raw, null);
}

fn decodePath(a: Allocator, raw: []const u8, fork: ?LocalFork) !Document {
    var lines = std.mem.tokenizeAny(u8, raw, "\r\n");
    const h = try std.json.parseFromSliceLeaky(Header, a, lines.next() orelse return error.EmptyArchive, .{});
    if (!std.mem.eql(u8, h.format, "pylon-session")) return error.UnsupportedArchive;
    const sequence_high_water = switch (h.version) {
        1 => 0,
        2 => h.sequence_high_water orelse return error.MissingSequenceHighWater,
        else => return error.UnsupportedArchive,
    };
    var rows: std.ArrayList(Row) = .empty;
    while (lines.next()) |raw_line| {
        const r = try std.json.parseFromSliceLeaky(Row, a, raw_line, .{});
        switch (r) {
            .item => |item| if (item != .object) return error.InvalidItem,
            .event => |ev| if (!portableEvent(ev.name) or ev.payload != .object) return error.InvalidEvent,
            .compaction_window => |window| {
                for (window.retained) |item| if (item != .object) return error.InvalidItem;
            },
            else => {},
        }
        try rows.append(a, r);
    }
    return .{ .local_fork = fork, .title = h.title, .rows = rows.items, .sequence_high_water = sequence_high_water };
}

pub fn encode(a: Allocator, doc: Document) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try line(&out.writer, Header{ .format = "pylon-session", .version = 2, .title = doc.title, .sequence_high_water = doc.sequence_high_water });
    for (doc.rows) |row| try line(&out.writer, row);
    return out.toOwnedSlice();
}

/// Reuse the same event allowlist and undo notices for an external Pylon
/// journal without opening, repairing or otherwise writing to that file.
pub fn fromJournalPath(a: Allocator, title: []const u8, high_water: u64, entries: []const Value) !Document {
    var out: std.Io.Writer.Allocating = .init(a);
    try line(&out.writer, Header{ .format = "pylon-session", .version = 2, .title = title, .sequence_high_water = high_water });
    var c = Capture{ .a = a, .w = &out.writer };
    for (entries) |entry| {
        const kind = journal.Kind.parse(frames.getStringField(entry.object, "type") orelse return error.InvalidEntry) orelse continue;
        try c.write(0, kind, entry.object);
    }
    return decode(a, out.written());
}

const JournalWriter = struct {
    a: Allocator,
    w: *std.Io.Writer,
    seq: u64 = 0,
    parent: ?u64 = null,
    now: i64,

    fn entry(j: *JournalWriter, kind: journal.Kind, fields: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(j.a, fields, .{});
        defer j.a.free(json);
        j.seq = try std.math.add(u64, j.seq, 1);
        try journal.writeEntry(j.w, kind, j.seq, j.parent, j.now, json);
        try j.w.writeByte('\n');
        j.parent = j.seq;
    }
};

pub fn openCopy(a: Allocator, source: *Session, doc: Document, title: []const u8) !*Session {
    return openCopyIn(a, source, source.workspace.path, doc, title);
}

/// Opens the copy in `workspace` rather than the source's own.
pub fn openCopyIn(a: Allocator, source: *Session, workspace: []const u8, doc: Document, title: []const u8) !*Session {
    var bytes: [12]u8 = undefined;
    source.rt.io.random(&bytes);
    const id: []const u8 = "sess-" ++ std.fmt.bytesToHex(bytes, .lower);
    return openAsIn(a, source, workspace, doc, title, id);
}

pub fn openAs(a: Allocator, source: *Session, doc: Document, title: []const u8, id: []const u8) !*Session {
    return openAsIn(a, source, source.workspace.path, doc, title, id);
}

fn openAsIn(a: Allocator, source: *Session, workspace: []const u8, doc: Document, title: []const u8, id: []const u8) !*Session {
    const rt = source.rt;
    const now = rt.nowMs();
    var out: std.Io.Writer.Allocating = .init(a);
    try line(&out.writer, .{ .type = "session", .id = id, .workspace = workspace, .created_at_ms = now });
    var j = JournalWriter{ .a = a, .w = &out.writer, .now = now, .seq = doc.sequence_high_water };
    // V1 archives carry only the selected entries. Their span IDs and
    // parent references provide the lower bound for the copy's sequence.
    for (doc.rows) |row| {
        if (row == .event) j.seq = @max(j.seq, journal.spanHighWater(row.event.name, row.event.payload.object));
    }
    const first_seq = j.seq;
    var first: ?[]const u8 = null;
    for (doc.rows, 0..) |row, index| {
        if (doc.import_tree) |layout| {
            j.parent = if (layout.parents[index]) |parent| first_seq + parent + 1 else null;
        }
        switch (row) {
            .turn => |label| try j.entry(.turn, .{ .label = label }),
            .item => |item| try j.entry(.item, .{ .item = item }),
            .semantic => |record| try j.entry(.semantic, .{ .record = record }),
            .compaction => |summary| {
                const retained = if (doc.import_tree) |layout| layout.retained.get(index) else null;
                if (retained) |items| {
                    try j.entry(.compaction, .{ .summary = summary, .retained = items });
                } else try j.entry(.compaction, .{ .summary = summary });
            },
            .compaction_window => |window| {
                try j.entry(.compaction, .{ .summary = window.summary, .retained = if (window.retained.len > 0) window.retained else null });
            },
            .branch_summary => |summary| try j.entry(.branch_summary, summary),
            .event => |ev| {
                var payload = ev.payload.object;
                if (std.mem.eql(u8, ev.name, "user.message") and first == null)
                    first = frames.getStringField(payload, "text");
                // Imported tool events must not populate a new kernel's variable
                // drawer or collide with its new shell / Python execution ids.
                for ([_][]const u8{ "id", "exec_id" }) |key| {
                    if (frames.getStringField(payload, key)) |old| {
                        try payload.put(a, key, .{ .string = try std.fmt.allocPrint(a, "{s}/{s}", .{ id, old }) });
                    }
                }
                _ = payload.orderedRemove("vars");
                try j.entry(.event, .{ .event = ev.name, .payload = Value{ .object = payload } });
            },
        }
    }
    if (doc.import_tree) |layout| {
        j.parent = first_seq + layout.leaf + 1;
        // The first physical branch may belong to a different root prompt.
        first = null;
        var current: ?usize = layout.leaf;
        while (current) |i| : (current = layout.parents[i]) {
            const row = doc.rows[i];
            if (row == .event and std.mem.eql(u8, row.event.name, "user.message"))
                first = frames.getStringField(row.event.payload.object, "text");
        }
    }
    try j.entry(.session_info, .{ .title = title, .title_auto = false, .first_prompt = if (first) |text| journal.utf8Prefix(text, 200) else null, .mode = source.policy().getMode().toString() });

    const path = try rt.store.rootFile(id);
    defer rt.allocator.free(path);
    // Registers this worker as the copy's writer until a client takes it elsewhere.
    if (!rt.mayOwn(id, false)) return error.SessionOwnedElsewhere;
    rt.sessions.mutex.lockUncancelable(rt.io);
    defer rt.sessions.mutex.unlock(rt.io);
    try rt.sessions.sessions.ensureUnusedCapacity(rt.allocator, 1);
    try fs.atomicCreateFile(a, rt.io, path, out.written(), .fromMode(0o600));
    errdefer std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
    const copy = try Session.open(rt, path, null);
    errdefer copy.destroy();
    if (doc.local_fork) |fork| {
        for (fork.attachments.items) |attachment| {
            try @import("image_replay.zig").copyAttachment(fork.source, attachment.seq, copy, first_seq + attachment.row + 1);
        }
    }
    if (doc.labels.len != 0) {
        const entries = @import("tree_entries.zig");
        const labels = try a.alloc(entries.Label, doc.labels.len);
        for (doc.labels, labels) |source_label, *dest| {
            dest.* = .{ .entry_id = first_seq + source_label.row + 1, .label = source_label.label, .ts_ms = now };
        }
        try entries.writeLabels(a, rt.io, copy.artifact_dir, labels);
    }
    rt.sessions.sessions.appendAssumeCapacity(copy);
    copy.updateIndex();
    return copy;
}

pub fn lastReply(a: Allocator, s: *Session) ![]const u8 {
    const Last = struct {
        text: std.Io.Writer.Allocating,
        err: ?anyerror = null,

        fn visit(c: *@This(), _: u64, kind: journal.Kind, obj: std.json.ObjectMap) void {
            if (kind != .event or !std.mem.eql(u8, frames.getStringField(obj, "event") orelse "", "llm.text_done")) return;
            const payload = frames.getObjectField(obj, "payload") orelse return;
            const text = frames.getStringField(payload, "text") orelse return;
            if (text.len == 0) return;
            c.text.clearRetainingCapacity();
            c.text.writer.writeAll(text) catch |err| {
                c.err = err;
            };
        }
    };
    s.event_log.mutex.lockUncancelable(s.rt.io);
    defer s.event_log.mutex.unlock(s.rt.io);
    var set = try s.event_log.journal.pathSet(a);
    var last = Last{ .text = .init(a) };
    try s.event_log.journal.forEachIn(&set, &last, Last.visit);
    if (last.err) |err| return err;
    if (last.text.written().len == 0) return error.NoAssistantReply;
    return last.text.toOwnedSlice();
}

pub const Role = enum { User, Assistant, Tool, System };

fn section(w: *std.Io.Writer, role: Role, body: []const u8) !void {
    try w.print("\n## {s}\n\n", .{@tagName(role)});
    var parts = std.mem.splitScalar(u8, body, '\n');
    while (parts.next()) |part| try w.print("> {s}\n", .{part});
}

pub fn markdown(a: Allocator, doc: Document) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("# {s}\n", .{doc.title});
    const heading_len = out.written().len;
    for (doc.rows) |row| switch (row) {
        .event => |ev| {
            const p = ev.payload.object;
            const eq = std.mem.eql;
            if (eq(u8, ev.name, "user.message")) {
                try section(w, .User, frames.getStringField(p, "text") orelse "");
            } else if (eq(u8, ev.name, "llm.text_done")) {
                try section(w, .Assistant, frames.getStringField(p, "text") orelse "");
            } else if (eq(u8, ev.name, "system.notice") or eq(u8, ev.name, "error")) {
                const role: Role = if (eq(u8, frames.getStringField(p, "transcript_role") orelse "", "Tool")) .Tool else .System;
                try section(w, role, frames.getStringField(p, "text") orelse frames.getStringField(p, "message") orelse "");
            } else if (eq(u8, ev.name, "ptc.exec_start") or eq(u8, ev.name, "shell.exec_start")) {
                try section(w, .Tool, frames.getStringField(p, "command") orelse frames.getStringField(p, "code") orelse "");
            } else if (eq(u8, ev.name, "ptc.exec_end") or eq(u8, ev.name, "shell.exec_end") or eq(u8, ev.name, "mcp.call_end")) {
                var body: std.Io.Writer.Allocating = .init(a);
                for ([_][]const u8{ "server", "tool", "stdout", "stderr", "subprocess_output", "error" }) |key| {
                    if (frames.getStringField(p, key)) |v| if (v.len != 0) {
                        if (body.written().len > 0) try body.writer.writeByte('\n');
                        try body.writer.writeAll(v);
                    };
                }
                if (body.written().len != 0) try section(w, .Tool, body.written());
            }
        },
        .semantic => {},
        .compaction => |summary| try section(w, .System, summary),
        .compaction_window => |window| try section(w, .System, window.summary),
        .branch_summary => |record| try section(w, .System, record.summary),
        else => {},
    };
    if (out.written().len == heading_len)
        try w.writeAll("\n<!-- pylon: empty transcript -->\n");
    return out.toOwnedSlice();
}

pub fn message(a: Allocator, rows: *std.ArrayList(Row), role: Role, body: []const u8) !void {
    const model_role: []const u8 = if (role == .Assistant) "assistant" else "user";
    const event_name: []const u8 = switch (role) {
        .User => "user.message",
        .Assistant => "llm.text_done",
        else => "system.notice",
    };
    const content = switch (role) {
        .Tool, .System => try std.fmt.allocPrint(a, "[{s}] {s}", .{ @tagName(role), body }),
        else => body,
    };
    if (role == .User) try rows.append(a, .{ .turn = journal.utf8Prefix(std.mem.sliceTo(body, '\n'), 60) });
    var item: std.json.ObjectMap = .empty;
    try item.put(a, "role", .{ .string = model_role });
    try item.put(a, "content", .{ .string = content });
    try rows.append(a, .{ .item = .{ .object = item } });
    var p: std.json.ObjectMap = .empty;
    try p.put(a, "text", .{ .string = body });
    if (role == .Tool) try p.put(a, "transcript_role", .{ .string = "Tool" });
    try rows.append(a, .{ .event = .{ .name = event_name, .payload = .{ .object = p } } });
}

/// Render a standalone local transcript. Session content is always escaped text.
pub fn html(a: Allocator, doc: Document) ![]const u8 {
    const transcript = try markdown(a, doc);
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll("<!doctype html><html><head><meta charset=utf-8><meta name=viewport content='width=device-width, initial-scale=1'><title>Pylon session</title><style>body{max-width:76ch;margin:3rem auto;padding:0 1rem;font:16px/1.6 system-ui;color-scheme:light dark}pre{white-space:pre-wrap;overflow-wrap:anywhere;font:inherit}</style></head><body><main><pre>");
    for (transcript) |c| switch (c) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        else => try w.writeByte(c),
    };
    try w.writeAll("</pre></main></body></html>\n");
    return out.toOwnedSlice();
}

pub fn readMarkdown(a: Allocator, raw: []const u8, filename: []const u8) !Document {
    if (!std.unicode.utf8ValidateSlice(raw)) return error.InvalidUtf8;
    const normalized = try std.mem.replaceOwned(u8, a, raw, "\r\n", "\n");
    var lines = std.mem.splitScalar(u8, normalized, '\n');
    const heading = lines.next() orelse "";
    var rows: std.ArrayList(Row) = .empty;
    var role: ?Role = null;
    var body: std.Io.Writer.Allocating = .init(a);
    var got_line = false;
    if (std.mem.startsWith(u8, heading, "# ")) {
        while (lines.next()) |l| {
            if (l.len == 0) continue;
            if (role == null and std.mem.eql(u8, l, "<!-- pylon: empty transcript -->") and std.mem.trim(u8, lines.rest(), " \t\r\n").len == 0)
                return .{ .title = heading[2..], .rows = rows.items };
            if (std.mem.startsWith(u8, l, "## ")) {
                const next = std.meta.stringToEnum(Role, l[3..]) orelse break;
                if (role) |r| try message(a, &rows, r, try body.toOwnedSlice());
                role = next;
                got_line = false;
            } else if (role != null and std.mem.startsWith(u8, l, "> ")) {
                if (got_line) try body.writer.writeByte('\n');
                try body.writer.writeAll(l[2..]);
                got_line = true;
            } else break;
        } else {
            if (role) |r| {
                try message(a, &rows, r, try body.toOwnedSlice());
                return .{ .title = heading[2..], .rows = rows.items };
            }
        }
    }
    // An ordinary Markdown note is one user message. Preserve its formatting.
    rows.clearRetainingCapacity();
    if (std.mem.trim(u8, normalized, " \n\t\r").len == 0) return error.EmptyMarkdown;
    try message(a, &rows, .User, normalized);
    return .{ .title = filename, .rows = rows.items };
}
