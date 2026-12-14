//! Common request format for the offline validator and the Python driver.
const std = @import("std");
const core = @import("../../core/values.zig");
const Value = std.json.Value;

pub fn listRequest(a: std.mem.Allocator, workspace: []const u8, home: []const u8) ![]const u8 {
    return core.stringify(a, .{ .command = "list", .workspace = workspace, .home = home });
}

pub fn validateParams(a: std.mem.Allocator, raw: []const u8) !void {
    const value = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
    if (value != .object) return error.InvalidParams;
}

// Preserve bare names and explicit ./paths for the shared Python resolver.
pub fn machineRequest(a: std.mem.Allocator, path: []const u8, params: ?[]const u8, workspace: []const u8, home: []const u8) ![]const u8 {
    if (params) |raw| try validateParams(a, raw);
    const target = try core.stringify(a, .{ .path = path, .workspace = workspace, .home = home });
    // Keep original JSON number tokens: Python must see exact integers.
    return if (params) |raw| std.fmt.allocPrint(a, "{s},\"params\":{s}}}", .{ target[0 .. target.len - 1], raw }) else target;
}

const encoding = @import("../../core/factory_prompt.zig");
pub const prompt = encoding.prompt;
pub const displayPrompt = encoding.displayPrompt;

/// Python consumes the full request before writing output; drain stdout and
/// stderr together so validation errors cannot deadlock a piped invocation.
pub fn validatorProcess(a: std.mem.Allocator, io: std.Io, argv: []const []const u8, input: []const u8) !std.process.RunResult {
    var child = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(io);
    const written = child.stdin.?.writeStreamingAll(io, input);
    child.stdin.?.close(io);
    child.stdin = null;
    var buffers: std.Io.File.MultiReader.Buffer(2) = undefined;
    var output: std.Io.File.MultiReader = undefined;
    output.init(a, io, buffers.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer output.deinit();
    while (output.fill(256, .none)) |_| {} else |err| if (err != error.EndOfStream) return err;
    try output.checkAnyError();
    const term = try child.wait(io);
    if (term.success()) try written;
    return .{ .term = term, .stdout = try output.toOwnedSlice(0), .stderr = try output.toOwnedSlice(1) };
}
