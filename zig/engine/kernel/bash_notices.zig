//! Completion messages contain diagnostic data. Only the standard inbox
//! wake, never command text, can initiate or steer a model turn.
const std = @import("std");
const core = @import("../../core/values.zig");
const Session = @import("../session/session.zig").Session;
const inbox = @import("../agent/rlm/inbox.zig");
const S = []const u8;

pub fn call(s: *Session, method: S, args: std.json.ObjectMap) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved_root = s.parent == null and !s.factory_cli and s.rt.paths.temporary_state == null;
    if (core.eq(method, "context")) {
        var active: usize = 0;
        var snapshot = try s.rt.sessions.loadedSnapshot(a);
        defer snapshot.deinit(a);
        for (snapshot.items) |child| {
            if (child.parent == s and child.isBusy()) active += 1;
        }
        return std.json.Stringify.valueAlloc(s.allocator, .{
            .directory = if (saved_root) try std.fs.path.join(a, &.{ s.artifact_dir, "bash" }) else null,
            .notify = saved_root,
            .active_subagents = active,
        }, .{});
    }
    if (!saved_root) return error.ResidentRootRequired;
    const data = std.json.Value{ .object = args };
    const id = core.text(data, "id");
    if (id.len != 32) return error.InvalidMessageId;
    for (id) |c| if (!std.ascii.isHex(c)) return error.InvalidMessageId;
    if (core.eq(method, "consumed")) {
        try inbox.withdrawBash(s, id);
        return s.allocator.dupe(u8, "true");
    }
    if (!core.eq(method, "completed")) return error.UnknownBashOperation;
    const pid = core.integer(data, "pid");
    if (pid <= 0 or core.field(data, "exit_code") != .integer) return error.MissingArgument;
    const sender = try a.print("{d}", .{pid});
    const message = try a.print("[bash-done pid:{s}] {s}exit {d}\n{s}\n{s}", .{
        sender,                     if (core.boolean(data, "stopped")) "stopped, " else "", core.integer(data, "exit_code"),
        core.text(data, "command"), core.text(data, "output_tail"),
    });
    try inbox.append(s, null, .{
        .id = id,
        .inbox_class = "bash-done",
        .sender = sender,
        .sender_session_id = s.id,
        .message = message,
        .arrived_at_ms = @intCast(s.rt.nowMs()),
        .wake = .steer,
    });
    _ = @import("../agent/steering.zig").wakeInbox(s, .steer) catch |err| {
        s.emitError("Bash notice queued but wake failed: {s}", .{@errorName(err)});
    };
    return s.allocator.dupe(u8, "true");
}

test "bash notices withdraw only the consumed command and count classes independently" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var rt: @import("../runtime.zig").Runtime = undefined;
    try @import("../composition.zig").init(&rt, t.allocator, t.io, .{ .home_dir = dir, .workspace = dir, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const owner = try rt.sessions.create(try rt.workspace(dir), "bash", "", .full_access);
    try t.expect(owner.tryBeginPrompt(false));
    defer owner.end();
    const msg = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"id":"0123456789abcdeffedcba9876543210","pid":42,"exit_code":2,"command":"false","output_tail":"diagnostic"}
    , .{});
    t.allocator.free(try call(owner, "completed", msg.object));
    try inbox.append(owner, null, .{
        .id = "11111111111111111111111111111111",
        .sender = "other",
        .sender_session_id = "other",
        .message = "keep this",
        .arrived_at_ms = 1,
    });
    const stats = try inbox.call(owner, &owner.turn.shell_cancel, .count, .empty);
    defer t.allocator.free(stats);
    const classes = core.field(try std.json.parseFromSliceLeaky(std.json.Value, a, stats, .{}), "classes");
    try t.expectEqual(1, core.integer(classes, "bash-done"));
    try t.expectEqual(1, core.integer(classes, "agent-message"));
    t.allocator.free(try call(owner, "consumed", msg.object));
    try t.expect((try inbox.notice(owner, .steer)) == null);
    const kept = try inbox.call(owner, &owner.turn.shell_cancel, .read, .empty);
    defer t.allocator.free(kept);
    try t.expect(std.mem.indexOf(u8, kept, "keep this") != null);
    try t.expect(std.mem.indexOf(u8, kept, "bash-done") == null);
}
