//! Read only journals listed by the workspace manager. Never attach, repair a
//! journal, run a kernel, or expose raw model context to the session picker.
const std = @import("std");
const j = @import("state/state_json.zig");
const Paths = @import("../shared/paths.zig").Paths;
const valid = @import("../../core/protocol/frames.zig").isValidSessionId;
const S = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

const Source = struct {
    id: S,
    parent: S,
    path: S,

    fn init(a: Allocator, paths: *const Paths, id: S, parent: S) !Source {
        if (!valid(id) or (parent.len > 0 and !valid(parent))) return error.InvalidSessionId;
        const custom = if (paths.environ_map) |env| env.get("PYLON_SESSION_DIR") else null;
        const path = if (parent.len > 0)
            try a.print("{s}/session-artifacts/{s}/rlm/{s}.jsonl", .{ paths.home, parent, id })
        else if (custom) |dir|
            try a.print("{s}/{s}.jsonl", .{ dir, id })
        else
            try a.print("{s}/sessions/{s}.jsonl", .{ paths.home, id });
        return .{ .id = try a.dupe(u8, id), .parent = try a.dupe(u8, parent), .path = path };
    }
};

pub const Mode = enum { messages, program };
const Scan = struct {
    query: S = "",
    mode: Mode = .messages,
    output: ?*std.Io.Writer = null,

    fn event(scan: Scan, entry: j.Value) !bool {
        if (!eq(u8, j.text(entry, "type"), "event")) return false;
        const name = j.text(entry, "event");
        const p = j.get(entry, "payload");
        if (scan.mode == .program) {
            if (!eq(u8, name, "ptc.exec_start")) return false;
            const code = j.text(p, "code");
            for ([_]S{ ".spawn(", ".gather(", ".factory.", ".batch(" }) |pattern| {
                if (std.mem.indexOf(u8, code, pattern) != null) {
                    try scan.output.?.print("{s}\n\n", .{code});
                    break;
                }
            }
            return false;
        }
        const user = eq(u8, name, "user.message");
        const assistant = eq(u8, name, "llm.text_done");
        if (user or assistant) {
            const body = j.text(p, "text");
            if (scan.output) |w| {
                try w.print("{s}  {s}\n\n", .{ if (user) "User" else "Assistant", body });
            } else return std.ascii.findIgnoreCase(body, scan.query) != null;
        } else if (scan.output) |w| {
            if (eq(u8, name, "error")) try w.print("Error  {s}\n\n", .{j.text(p, "message")});
            if (eq(u8, name, "ptc.exec_start")) try w.print("Python  {s}\n\n", .{j.text(p, "code")});
        }
        return false;
    }

    fn read(scan: Scan, io: std.Io, source: Source) !bool {
        const file = try std.Io.Dir.cwd().openFile(io, source.path, .{ .follow_symlinks = false });
        defer file.close(io);
        var buffer: [16384]u8 = undefined;
        var reader = file.reader(io, &buffer);
        var line: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
        defer line.deinit();
        var parsed = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer parsed.deinit();
        var header = true;
        while (true) {
            line.clearRetainingCapacity();
            _ = reader.interface.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
                // The writer may be between the body and its trailing newline.
                error.EndOfStream => return false,
                else => return err,
            };
            reader.interface.toss(1);
            const bytes = line.written();
            if (!header and std.mem.indexOf(u8, bytes, "\"event\"") == null) continue;
            _ = parsed.reset(.retain_capacity);
            const entry = try std.json.parseFromSliceLeaky(j.Value, parsed.allocator(), bytes, .{});
            if (header) {
                if (!eq(u8, j.text(entry, "type"), "session") or !eq(u8, j.text(entry, "id"), source.id) or
                    !eq(u8, j.text(entry, "parent_id"), source.parent)) return error.WrongSession;
                header = false;
            } else if (try scan.event(entry)) return true;
        }
    }
};

pub fn preview(a: Allocator, io: std.Io, paths: *const Paths, id: S, parent: S, mode: Mode) !S {
    const source = try Source.init(a, paths, id, parent);
    var output: std.Io.Writer.Allocating = .init(a);
    const scan: Scan = .{ .mode = mode, .output = &output.writer };
    _ = scan.read(io, source) catch |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    if (output.written().len == 0) return if (mode == .program) "No spawn program recorded" else "No messages recorded yet";
    return std.mem.trimEnd(u8, output.written(), "\n");
}

// A search owns the query and IDs, independent of arriving manager snapshots.
// Retain matching IDs only, never an in-memory copy of the workspace history.
pub const Search = struct {
    const heap = std.heap.smp_allocator;
    arena: std.heap.ArenaAllocator = .init(heap),
    io: std.Io,
    sources: std.ArrayList(Source) = .empty,
    query: S = "",
    hits: std.StringHashMapUnmanaged(void) = .empty,
    failed: usize = 0,
    done: std.atomic.Value(bool) = .init(false),
    future: std.Io.Future(void) = undefined,

    pub fn start(io: std.Io, paths: *const Paths, roots: []const j.Value, query: S) !*Search {
        const job = try heap.create(Search);
        job.* = .{ .io = io };
        errdefer job.destroy();
        const a = job.arena.allocator();
        job.query = try a.dupe(u8, query);
        for (roots) |root| {
            try job.sources.append(a, try Source.init(a, paths, j.text(root, "id"), ""));
            for (j.items(j.get(root, "children"))) |child| {
                try job.sources.append(a, try Source.init(a, paths, j.text(child, "session_id"), j.text(child, "parent_session_id")));
            }
        }
        job.future = try io.concurrent(run, .{job});
        return job;
    }

    fn run(job: *Search) void {
        defer job.done.store(true, .release);
        const scan: Scan = .{ .query = job.query };
        for (job.sources.items) |source| {
            job.io.checkCancel() catch return;
            const hit = scan.read(job.io, source) catch |err| switch (err) {
                error.FileNotFound => continue, // Unsaved root.
                error.Canceled => return,
                else => {
                    job.failed += 1;
                    continue;
                },
            };
            if (hit) job.hits.put(job.arena.allocator(), source.id, {}) catch {
                job.failed += 1;
            };
        }
    }

    fn destroy(job: *Search) void {
        job.arena.deinit();
        heap.destroy(job);
    }

    pub fn stop(job: *Search) void {
        job.future.cancel(job.io);
        job.destroy();
    }
};

test "message search ignores tool text, errors and model context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scan: Scan = .{ .query = "two WORDS" };
    for ([_]S{ "user.message", "llm.text_done", "error", "ptc.stdout_delta", "llm.reasoning_done" }, 0..) |name, i| {
        const bytes = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .type = "event", .event = name, .payload = .{ .text = "one Two words!" } }, .{});
        const entry = try std.json.parseFromSliceLeaky(j.Value, arena.allocator(), bytes, .{});
        try std.testing.expectEqual(i < 2, try scan.event(entry));
    }
}
