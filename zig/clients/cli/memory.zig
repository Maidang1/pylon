//! Owner-only controls. The model can search enabled scopes but cannot opt in.
const std = @import("std");
const core = @import("../shared/client.zig");
const memory = @import("../../core/project_memory.zig");
const eq = core.eq;

const usage =
    \\pylon-agent memory [status|list|search QUERY]
    \\pylon-agent memory enable project|personal [--auto]
    \\pylon-agent memory disable project|personal
    \\pylon-agent memory add project|personal TEXT
    \\pylon-agent memory forget project|personal ID|all
    \\
    \\Project notes apply only in this workspace. Personal notes apply everywhere.
    \\Enabled matches may be sent to the model and saved in session history.
    \\--auto learns recognized conventions locally from completed turns. Enable
    \\without --auto to stop learning. Disable pauses recall and retains notes.
    \\List includes disabled notes. Forget deletes notes, leaving past chats intact.
;

fn output(ctx: *core.Context, value: anytype) !u8 {
    try ctx.print("{s}\n", .{try std.json.Stringify.valueAlloc(ctx.allocator, value, .{})});
    return 0;
}

const Status = struct {
    enabled: bool,
    auto: bool,
    count: usize,

    fn of(index: memory.Index) Status {
        return .{ .enabled = index.enabled, .auto = index.auto, .count = index.entries.len };
    }
};

pub fn run(ctx: *core.Context, args: []const []const u8) !u8 {
    const store: memory.Store = .{
        .a = ctx.allocator,
        .io = ctx.io,
        .home = ctx.paths.home,
        .workspace = try std.Io.Dir.cwd().realPathFileAlloc(ctx.io, ctx.paths.workspace, ctx.allocator),
    };
    const cmd = if (args.len == 0) "status" else args[0];
    if (eq(cmd, "--help") or eq(cmd, "-h")) {
        try ctx.print("{s}\n", .{usage});
        return 0;
    }
    if (eq(cmd, "search") and args.len >= 2)
        return output(ctx, try store.search(try std.mem.join(ctx.allocator, " ", args[1..]), 10));
    if (eq(cmd, "list") and args.len == 1)
        return output(ctx, .{ .project = try store.read(.project), .personal = try store.read(.personal) });
    if (args.len >= 2) {
        const scope = std.meta.stringToEnum(memory.Scope, args[1]) orelse return ctx.fail(usage);
        if (eq(cmd, "enable") and (args.len == 2 or (args.len == 3 and eq(args[2], "--auto")))) {
            try store.configure(scope, true, args.len == 3);
        } else if (eq(cmd, "disable") and args.len == 2) {
            try store.configure(scope, false, false);
        } else if (eq(cmd, "add") and args.len >= 3) {
            const note = std.mem.trim(u8, try std.mem.join(ctx.allocator, " ", args[2..]), " \t\r\n");
            store.add(scope, note, .{ .kind = .cli }, null) catch |err| switch (err) {
                error.MemoryDisabled => return ctx.fail("Enable this scope before adding memories."),
                error.InvalidMemory => return ctx.fail("Use one non-empty line of up to 384 UTF-8 bytes."),
                error.SensitiveMemory => return ctx.fail("Refusing to save potentially sensitive text."),
                error.MemoryFull => return ctx.fail("This scope has 128 memories. Forget an entry first."),
                else => return err,
            };
        } else if (eq(cmd, "forget") and args.len == 3) {
            try store.forget(scope, args[2]);
        } else return ctx.fail(usage);
    } else if (!eq(cmd, "status")) return ctx.fail(usage);
    return output(ctx, .{
        .project = Status.of(try store.read(.project)),
        .personal = Status.of(try store.read(.personal)),
    });
}
