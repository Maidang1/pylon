const std = @import("std");
const process = @import("../../../core/process.zig");
const S = []const u8;
const Allocator = std.mem.Allocator;

const Result = struct { text: S = "", @"error": ?S = null };

fn load(a: Allocator, io: std.Io, home: S, selector: S) !Result {
    // Avoid starting an interpreter on the default path. A home override of a
    // bundled file is meaningful even without a model-prompts.toml.
    const model = std.fs.path.basename(selector);
    const builtin = [_]struct { prefix: S, file: S, text: S }{
        .{ .prefix = "glm-5.3", .file = "bash-over-subprocess.md", .text = "Use await rlm.bash(command) for shell work. Wait for the job and check exit status and output before using its results." },
        .{ .prefix = "gemini-4-neon", .file = "neon-async-v2.md", .text = "The Python cell already runs on an event loop. Use top-level await on SDK coroutines and keep gathered tasks tied to the current cell." },
    };
    for ([_]S{ "model-prompts.toml", builtin[0].file, builtin[1].file }) |name| {
        const path = try std.fs.path.join(a, &.{ home, name });
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        break;
    } else {
        for (builtin) |item| if (std.ascii.startsWithIgnoreCase(model, item.prefix)) return .{ .text = item.text };
        return .{};
    }
    const shipped = try std.json.Stringify.valueAlloc(a, builtin, .{});
    const result = try process.capture(a, io, .{
        .token = null,
        .argv = &.{ "python3", "-I", "-S", "-c", @embedFile("model_prompts.py"), home, selector, shipped },
        .timeout_ms = 5000,
        .max_output = 1024 * 1024,
    });
    if (!result.term.success()) return error.ModelPromptReaderFailed;
    return std.json.parseFromSliceLeaky(Result, a, result.stdout, .{});
}

pub fn write(a: Allocator, io: std.Io, w: *std.Io.Writer, diags: *std.ArrayList([]u8), home: S, raw: S) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const selector = if (std.mem.lastIndexOfScalar(u8, raw, ':')) |i|
        if (@import("../../../core/protocol/launch.zig").thinkingLevel(raw[i + 1 ..]) != null) raw[0..i] else raw
    else
        raw;
    const result = load(arena.allocator(), io, home, selector) catch |err| Result{ .@"error" = @errorName(err) };
    if (result.@"error") |why| {
        try diags.append(a, try a.print("model-prompts.toml: {s}. No model-specific instructions were applied.", .{why}));
        return;
    }
    if (result.text.len != 0) try w.print("\n{s}\n", .{result.text});
}
