//! Short, workspace-scoped requests for the agents picker. Cross-session
//! receipts belong to their recipient, not to the chat's event stream.
const std = @import("std");
const client = @import("../shared/client.zig");
const j = @import("state/state_json.zig");
const State = @import("state/state.zig").State;
const S = []const u8;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;

fn connect(s: *State, ctx: *client.Context, a: Allocator) !client.Connection {
    const paths = s.paths orelse return error.NoDaemon;
    ctx.* = .{
        .allocator = a,
        .io = s.io orelse return error.NoDaemon,
        .env = @constCast(paths.environ_map orelse return error.NoDaemon),
        .paths = paths.*,
        .mute_errors = true,
    };
    var c = try client.Connection.open(ctx);
    errdefer c.deinit();
    _ = try c.request("workspace.select", .{ .path = s.workspace }, "workspace.selected");
    return c;
}

pub fn reply(s: *State, a: Allocator, row: anytype, message: S) !S {
    var ctx: client.Context = undefined;
    var c = try connect(s, &ctx, a);
    defer c.deinit();
    const child = row.kind == .child;
    // A saved family needs its root loaded before the scheduler can restore
    // a completed child. Do this only on submit, never on browse or watch.
    errdefer if (ctx.last_error) |failure| {
        s.session_browser_error = s.str(failure) catch "Could not send reply";
    };
    if (child and row.inactive) _ = try c.snapshot(row.root, false);
    const from = if (child) try a.print("session:{s}", .{row.root}) else null;
    const parent = if (child and !eq(u8, row.parent, row.root)) row.parent else null;
    const target = try a.print("{s}:{s}", .{ if (child) "child" else "session", row.id });
    const response = try c.request("rlm.send", .{ .from = from, .parent_session_id = parent, .target = target, .message = message, .delivery_mode = "follow_up" }, "rlm.sent");
    const receipt = j.get(response, "payload");
    if (!eq(u8, j.text(receipt, "session_id"), row.id)) return error.UnexpectedRecipient;
    const wake = j.text(receipt, "wake_error");
    return a.print("Reply {s} · {s}{s}{s}", .{ j.text(receipt, "delivery_status"), row.label, if (wake.len > 0) " · wake failed: " else "", wake });
}

pub const Run = struct { id: S, driver: S, owner: S, name: S, state: S };

// The public runs view identifies the driver, but not the session that
// launched it. Read just the owner from the matching local record. Never
// follow machine paths, load the spec or execute anything in the workspace.
fn owner(s: *State, a: Allocator, id: S) !S {
    if (id.len != 32) return "";
    for (id) |c| if (!std.ascii.isHex(c)) return "";
    const path = try a.print("{s}/factory-runs/{s}.json", .{ s.paths.?.home, id });
    const file = try std.Io.Dir.cwd().openFile(s.io.?, path, .{ .follow_symlinks = false });
    defer file.close(s.io.?);
    var buf: [8192]u8 = undefined;
    var reader = file.reader(s.io.?, &buf);
    var json = std.json.Reader.init(std.heap.smp_allocator, &reader.interface);
    defer json.deinit();
    const record = try std.json.parseFromTokenSourceLeaky(struct { owner: S }, a, &json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    return record.owner;
}

pub const Runs = struct {
    arena: std.heap.ArenaAllocator,
    scope: S,
    items: []const Run,
    all: bool = false,
    selected: usize = 0,

    pub fn load(s: *State, scratch: Allocator, root: S) !Runs {
        var ctx: client.Context = undefined;
        var c = try connect(s, &ctx, scratch);
        defer c.deinit();
        const event = try c.request("factory.control", .{ .action = "runs" }, "factory.activity");
        var arena = std.heap.ArenaAllocator.init(s.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var runs: std.ArrayList(Run) = .empty;
        for (j.items(j.get(j.get(event, "payload"), "runs"))) |run| {
            const id = j.text(run, "run_id");
            try runs.append(a, .{
                .id = try a.dupe(u8, id),
                .driver = try a.dupe(u8, j.text(run, "session_id")),
                .owner = owner(s, a, id) catch "",
                .name = try a.dupe(u8, std.fs.path.basename(try @import("factory_view.zig").name(scratch, run))),
                .state = try a.dupe(u8, j.text(run, "state")),
            });
        }
        const scope = try a.dupe(u8, root);
        return .{ .arena = arena, .scope = scope, .items = runs.items };
    }

    pub fn filtered(r: Runs, a: Allocator) ![]const Run {
        if (r.all) return r.items;
        var rows: std.ArrayList(Run) = .empty;
        for (r.items) |run| {
            if (eq(u8, run.owner, r.scope) or eq(u8, run.driver, r.scope)) try rows.append(a, run);
        }
        return rows.items;
    }
};
