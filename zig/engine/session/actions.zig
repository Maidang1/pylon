const std = @import("std");
const Session = @import("session.zig").Session;
const archive = @import("archive.zig");
const frames = @import("../../core/protocol/frames.zig");
const fs = @import("../../core/fs.zig");
const tree = @import("tree.zig");
const session_file = @import("session_file.zig");
const Allocator = std.mem.Allocator;

pub const Command = enum { fork, tree, rename, @"export", import, copy, info, transcript };

pub fn parse(cmd: []const u8) ?Command {
    const prefix = "session.";
    if (!std.mem.startsWith(u8, cmd, prefix)) return null;
    return std.meta.stringToEnum(Command, cmd[prefix.len..]);
}

pub const Result = union(enum) {
    attach: *Session,
    reply: struct { event: []const u8, payload: []const u8 },
};

fn reply(a: Allocator, event: []const u8, value: anytype) !Result {
    return .{ .reply = .{ .event = event, .payload = try std.json.Stringify.valueAlloc(a, value, .{}) } };
}

pub fn validateTitle(raw: []const u8) ![]const u8 {
    const title = std.mem.trim(u8, raw, " \r\n\t");
    if (title.len == 0 or std.mem.indexOfAny(u8, title, "\r\n") != null) return error.ExpectedSingleLineTitle;
    return title;
}

pub fn rename(s: *Session, p: std.json.ObjectMap) ![]const u8 {
    const title = try validateTitle(frames.getStringField(p, "title") orelse return error.MissingTitle);
    try s.rename(title);
    return title;
}

fn importFile(a: Allocator, s: *Session, path: []const u8, p: std.json.ObjectMap) !*Session {
    const resuming = frames.getBoolField(p, "resume") orelse false;
    const title = frames.getStringField(p, "title");
    const branch_id = frames.getStringField(p, "branch_id");
    if (frames.getBoolField(p, "all_branches") orelse false) {
        if (resuming or branch_id != null) return error.AllBranchesOnlyForFreshCopy;
        const doc = try session_file.readAllBranches(a, s.rt.io, path);
        return archive.openCopy(a, s, doc, try validateTitle(title orelse doc.title));
    }
    if (resuming and branch_id != null) return error.BranchOnlyForCopy;
    if (!resuming) {
        const doc = try session_file.readBranch(a, s.rt.io, path, branch_id);
        return archive.openCopy(a, s, doc, try validateTitle(title orelse doc.title));
    }
    if (title != null) return error.TitleOnlyForCopy;
    const canonical = try std.Io.Dir.cwd().realPathFileAlloc(s.rt.io, path, a);
    const stem = std.fs.path.stem(canonical);
    if (frames.isValidSessionId(stem)) {
        const managed = try s.rt.store.rootFile(stem);
        defer s.rt.allocator.free(managed);
        if (std.mem.eql(u8, canonical, try fs.canonical(a, s.rt.io, managed)))
            return s.rt.sessions.get(stem) orelse error.UnknownSession;
    }
    // Continue a managed copy on subsequent opens. Never append Pylon rows
    // to a foreign journal, even if its header ID matches a local session.
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(try fs.canonical(a, s.rt.io, s.workspace.path));
    hash.update("\x00");
    hash.update(canonical);
    const digest = hash.finalResult();
    const id = "import-" ++ std.fmt.bytesToHex(digest[0..12].*, .lower);
    if (s.rt.sessions.get(id)) |existing| return existing;
    const doc = try session_file.read(a, s.rt.io, canonical);
    return archive.openAs(a, s, doc, try validateTitle(doc.title), id);
}

/// `copy_workspace` receives forks; it defaults to the workspace of `s`.
pub fn run(a: Allocator, s: *Session, cmd: Command, p: std.json.ObjectMap, copy_workspace: ?[]const u8) !Result {
    switch (cmd) {
        .info => {
            const snap = try s.snapshotJson();
            defer s.allocator.free(snap);
            return .{ .reply = .{ .event = "session.info_result", .payload = try a.dupe(u8, snap) } };
        },
        .rename => return reply(a, "session.renamed", .{ .title = try rename(s, p) }),
        .fork, .tree => {
            const id: ?u64 = if (p.contains("turn_id")) id: {
                const n = frames.getIntField(p, "turn_id") orelse return error.ExpectedTurnId;
                if (n <= 0) return error.ExpectedTurnId;
                break :id @intCast(n);
            } else null;
            if (cmd == .tree and id == null)
                return .{ .reply = .{ .event = "session.tree_result", .payload = try tree.list(a, s) } };
            const point: tree.Point = if (id) |n| (if (cmd == .tree) .{ .after = n } else .{ .before = n }) else .current;
            // A CLI fork by ID can copy a different project's history into
            // the selected workspace without attaching to the source.
            const selector = if (cmd == .fork) frames.getStringField(p, "source_session_id") else null;
            const source = if (selector) |name| try s.rt.sessions.bySelector(s.workspace, name) else s;
            const doc = try archive.captureFork(a, source, point, true);
            const title = if (frames.getStringField(p, "title")) |value|
                try validateTitle(value)
            else if (id) |n|
                try std.fmt.allocPrint(a, "{s} {s} turn #{d}", .{ doc.title, if (cmd == .tree) "through" else "before", n })
            else
                try std.fmt.allocPrint(a, "Fork of {s}", .{doc.title});
            return .{ .attach = try archive.openCopyIn(a, s, copy_workspace orelse s.workspace.path, doc, title) };
        },
        .transcript => {
            const doc = try archive.decode(a, try archive.capture(a, s, .current, true));
            return reply(a, "session.transcript", .{ .text = try archive.markdown(a, doc) });
        },
        .copy => {
            const scope = frames.getStringField(p, "scope") orelse "last";
            const text = if (std.mem.eql(u8, scope, "last"))
                try archive.lastReply(a, s)
            else if (std.mem.eql(u8, scope, "all"))
                try archive.markdown(a, try archive.decode(a, try archive.capture(a, s, .current, false)))
            else
                return error.InvalidCopyScope;
            return reply(a, "session.copied", .{ .scope = scope, .text = text });
        },
        .@"export", .import => {
            const raw_path = frames.getStringField(p, "path") orelse if (cmd == .@"export") try std.fmt.allocPrint(a, "{s}.html", .{s.id}) else return error.MissingPath;
            const path = try std.fs.path.resolveAlloc(a, &.{ s.workspace.path, raw_path });
            const ext = std.fs.path.extension(path);
            const md = std.ascii.eqlIgnoreCase(ext, ".md") or std.ascii.eqlIgnoreCase(ext, ".markdown");
            const html = cmd == .@"export" and std.ascii.eqlIgnoreCase(ext, ".html");
            if (!md and !html and !std.ascii.eqlIgnoreCase(ext, ".jsonl")) return error.ExpectedMarkdownOrJsonl;
            if (cmd == .import) {
                if (frames.getBoolField(p, "list_branches") orelse false) {
                    if (frames.getStringField(p, "branch_id") != null or (frames.getBoolField(p, "resume") orelse false) or (frames.getBoolField(p, "all_branches") orelse false))
                        return error.ListBranchesOnly;
                    return reply(a, "session.import_branches", .{ .path = path, .branches = try session_file.listBranches(a, s.rt.io, path) });
                }
                return .{ .attach = try importFile(a, s, path, p) };
            }
            const raw = try archive.capture(a, s, .current, true);
            const content = if (html) try archive.html(a, try archive.decode(a, raw)) else if (md) try archive.markdown(a, try archive.decode(a, raw)) else raw;
            try fs.atomicCreateFile(a, s.rt.io, path, content, .fromMode(0o600));
            return reply(a, "session.exported", .{ .path = path });
        },
    }
}
