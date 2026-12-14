//! Prime daemon controls for the attached Python kernel's rlm.bash handles.
const std = @import("std");
const core = @import("../shared/client.zig");
const KernelBash = @import("../../core/protocol/commands.zig").KernelBash;
const V = core.Value;

fn request(b: anytype, payload: KernelBash) !V {
    try b.conn.sendCommand(.{ .@"kernel.bash" = payload });
    const result = try b.wait("kernel.bash_result");
    if (core.field(result, "error") == .string) return b.fail(core.text(result, "error"));
    return result;
}

/// Count before list truncation. A session without a worker has no live handles.
pub fn liveCount(b: anytype) !usize {
    const count = core.field(try request(b, .{ .action = .count }), "count");
    if (count != .integer or count.integer < 0) return b.fail("Invalid kernel bash count");
    return @intCast(count.integer);
}

pub fn handle(b: anytype, p: V) !bool {
    const action: @FieldType(KernelBash, "action") = if (core.eq(b.command, "list_kernel_bash"))
        .list
    else if (core.eq(b.command, "tail_kernel_bash"))
        .tail
    else if (core.eq(b.command, "kill_kernel_bash"))
        .kill
    else
        return false;

    var payload = KernelBash{ .action = action };
    if (action != .list) {
        const id = core.text(p, "activityId");
        if (std.mem.trim(u8, id, " \r\n\t").len == 0) return b.fail("activityId is required");
        payload.activity_id = id;
    }
    if (action == .tail) {
        if (p.object.get("lines")) |lines| {
            if (lines != .integer or lines.integer < 1 or lines.integer > 200)
                return b.fail("lines must be between 1 and 200");
            payload.lines = @intCast(lines.integer);
        }
    }
    const result = try request(b, payload);
    switch (action) {
        .list => try b.send(.{ .activities = core.field(result, "activities") }),
        .tail => try b.send(.{ .id = payload.activity_id.?, .tail = core.field(result, "tail") }),
        .kill => try b.send(.{ .id = payload.activity_id.?, .killed = core.field(result, "killed") }),
        .count => unreachable,
    }
    return true;
}
