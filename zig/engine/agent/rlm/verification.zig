//! One independent observation per completed batch of turns. Use the host
//! shell tool so hooks, approval, sandbox selection and cancellation all apply.
const std = @import("std");
const frames = @import("../../../core/protocol/frames.zig");
const tools = @import("../../kernel/tools.zig");
const Arguments = @import("../../extensibility/hooks/tool_use.zig").Invocation.Arguments;
const Session = @import("../../session/session.zig").Session;
const Allocator = std.mem.Allocator;

pub const Evidence = struct {
    passed: bool,
    json: []u8,
};

pub fn restored(a: Allocator, command: []const u8, passed: bool) !Evidence {
    var obj = try frames.JsonObject.init(a);
    defer obj.deinit();
    try obj.str("command", command);
    try obj.boolean("passed", passed);
    return .{ .passed = passed, .json = try obj.finish() };
}

const Output = struct {
    exit_code: i64,
    stdout: []const u8,
    stderr: []const u8,
    timed_out: bool,
    truncated: bool,
};

fn evidence(a: Allocator, command: []const u8, output: ?Output, failure: ?[]const u8) !Evidence {
    const passed = if (output) |r| failure == null and r.exit_code == 0 and !r.timed_out else false;
    var obj = try frames.JsonObject.init(a);
    defer obj.deinit();
    try obj.str("command", command);
    try obj.boolean("passed", passed);
    if (failure) |reason| try obj.str("error", reason[0..@min(reason.len, 4096)]);
    if (output) |r| {
        try obj.int("exit_code", r.exit_code);
        try obj.boolean("timed_out", r.timed_out);
        try obj.boolean("truncated", r.truncated or r.stdout.len > 4096 or r.stderr.len > 4096);
        try obj.str("stdout", r.stdout[0..@min(4096, r.stdout.len)]);
        try obj.str("stderr", r.stderr[0..@min(4096, r.stderr.len)]);
    }
    return .{ .passed = passed, .json = try obj.finish() };
}

pub fn run(child: *Session, command: []const u8) !Evidence {
    const a = child.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var input: Arguments = .{ .value = .empty };
    try input.value.put(scratch, "cmd", .{ .string = command });
    var outcome = tools.dispatch(child, &child.turn.shell_cancel, "sh.run", null, scratch, &input, null);
    defer outcome.deinit(a);
    const raw = switch (outcome) {
        .ok => |json| json,
        .err, .mcp_err => |reason| return evidence(a, command, null, reason),
    };
    const output = try std.json.parseFromSliceLeaky(Output, scratch, raw, .{ .ignore_unknown_fields = true });
    // A hook may replace a command. Its success cannot prove the requested check.
    const effective = frames.getStringField(input.value, "cmd") orelse "";
    if (!std.mem.eql(u8, command, effective) or input.value.contains("cwd")) {
        return evidence(a, command, null, "PreToolUse changed the verification command or working directory");
    }
    return evidence(a, command, output, null);
}

test "rlm coordination requires zero exit and no timeout for acceptance" {
    const a = std.testing.allocator;
    var output: Output = .{ .exit_code = 7, .stdout = "passed", .stderr = "bad", .timed_out = false, .truncated = false };
    const fail = try evidence(a, "check", output, null);
    defer a.free(fail.json);
    try std.testing.expect(!fail.passed);
    output.exit_code = 0;
    output.timed_out = true;
    const timeout = try evidence(a, "check", output, null);
    defer a.free(timeout.json);
    try std.testing.expect(!timeout.passed);
    output.timed_out = false;
    const pass = try evidence(a, "check", output, null);
    defer a.free(pass.json);
    try std.testing.expect(pass.passed);
}
