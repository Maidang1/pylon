//! User-entered Bash inside /btw. No main turn, tool span, journal or public approval.
const std = @import("std");
const process = @import("../../core/process.zig");
const sandbox = @import("../policy/sandbox/sandbox.zig");
const hooks = @import("../extensibility/hooks/hooks.zig");
const consult = @import("consult.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;
const max_bytes = 50 * 1024;
const max_lines = 2000;

pub const Completed = struct {
    output: Text,
    exit_code: i64,
    truncated: bool,
    seed: Text,
};

pub const Command = struct {
    command: Text,
    mode: @import("../../core/protocol/frames.zig").PermissionMode,
    token: process.CancelToken = .{},

    pub fn execute(self: *Command, run: *consult.Run) !consult.Result {
        const s = run.s;
        const io = s.rt.io;
        const a = run.arena.allocator();
        const cwd = s.workspace.path;
        const policy = s.policy();
        const mode = self.mode;
        const profile = s.rt.sandboxProfile(mode);
        const verdict = policy.check(.{
            .effect = .exec,
            .command = self.command,
            .cwd = cwd,
            .sandboxed = profile != .none,
        });
        if (verdict == .deny or (mode == .plan and profile != .read_only))
            return .{ .failure = "Plan mode requires a read-only sandbox for side Bash. Command not run." };
        // A private command cannot borrow an approved /bin/sh invocation or
        // send a !! command to an external reviewer. Ask its owner once instead.
        if (mode == .ask or verdict != .allow or (profile == .none and mode != .full_access)) {
            const warning = if (profile == .none) "outside the sandbox" else "in the workspace sandbox";
            const prompt = try a.print("Run Bash once {s} in {s}?\n$ {s}", .{ warning, cwd, self.command });
            if (!run.confirm(prompt)) return .{ .failure = "Side Bash rejected. Command not run." };
        }
        if (self.token.isCancelled() or s.rt.isStopping()) return error.Interrupted;
        if (mode != policy.getMode()) return .{ .failure = "Permission mode changed. Submit the command again." };

        // Honor Bash blockers without emitting hook records or queuing hook
        // context in the main agent. Never execute a rewrite under the old grant.
        var input: std.json.ObjectMap = .empty;
        try input.put(a, "cmd", .{ .string = self.command });
        const payload = try hooks.buildToolPayloadJson(a, .PreToolUse, s.id, cwd, "sh.run", input, null, null);
        var pre = try hooks.runEvent(s.allocator, io, s.hookContext(&self.token), .PreToolUse, "sh.run", &.{"Bash"}, payload);
        defer pre.deinit(s.allocator);
        if (pre.decision == .block)
            return .{ .failure = try a.print("Blocked by PreToolUse hook: {s}", .{pre.reason}) };
        if (pre.updated_input_json != null)
            return .{ .failure = "PreToolUse changed the command. Side Bash cannot run a rewritten command." };

        const inner: []const Text = &.{ "/bin/bash", "-c", self.command };
        const argv = if (profile == .none) inner else try sandbox.wrap(a, io, s.rt.sandbox, .{ .profile = profile, .workspace = cwd }, inner);
        if (mode != policy.getMode()) return .{ .failure = "Permission mode changed. Submit the command again." };
        if (self.token.isCancelled() or s.rt.isStopping()) return error.Interrupted;
        run.progress(.{ .@"consult.bash.start" = .{ .text = profile.toString() } });
        var output: Output = .{ .run = run };
        var stdout: Pipe = .{ .output = &output };
        var stderr: Pipe = .{ .output = &output };
        if (self.token.isCancelled()) return error.Interrupted;
        var result = process.run(s.allocator, io, .{
            .argv = argv,
            .cwd = cwd,
            .token = &self.token,
            .timeout_ms = 120_000,
            .stdout_sink = .{ .ctx = &stdout, .write = Pipe.write },
            .stderr_sink = .{ .ctx = &stderr, .write = Pipe.write },
        }) catch |err| return .{ .failure = try a.print("Failed to run side Bash: {s}", .{@errorName(err)}) };
        defer result.deinit(s.allocator);
        if (result.cancelled) return error.Interrupted;
        if (result.timed_out) return .{ .failure = "Side Bash timed out after 120 seconds." };
        if (stdout.len != 0) try output.push("�");
        if (stderr.len != 0) try output.push("�");
        const tail = output.tail.finish();
        return .{ .bash = .{
            .output = tail,
            .exit_code = result.exit_code,
            .truncated = output.tail.truncated,
            .seed = if (run.question.len == 0) "" else try seed(a, tail, result.exit_code, output.tail.truncated),
        } };
    }
};

fn seed(a: Allocator, text: Text, code: i64, truncated: bool) !Text {
    var result: std.ArrayList(u8) = .empty;
    const output = std.mem.trimEnd(u8, text, "\n");
    if (output.len == 0) {
        try result.appendSlice(a, "(no output)");
    } else {
        var ticks: usize = 0;
        var width: usize = 3;
        for (output) |byte| {
            ticks = if (byte == '`') ticks + 1 else 0;
            width = @max(width, ticks + 1);
        }
        try result.appendNTimes(a, '`', width);
        try result.print(a, "\n{s}\n", .{output});
        try result.appendNTimes(a, '`', width);
    }
    if (code != 0) try result.print(a, "\n\nCommand exited with code {d}", .{code});
    if (truncated) try result.appendSlice(a, "\n\n[Output truncated.]");
    return result.items;
}

// Keep a bounded suffix even for commands exceeding the normal per-pipe
// capture limit. A little slack avoids moving the window on every short read.
const Tail = struct {
    bytes: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    fn append(self: *Tail, a: Allocator, data: Text) !void {
        try self.bytes.appendSlice(a, data);
        if (self.bytes.items.len > 2 * max_bytes) {
            const rest = self.bytes.items[self.bytes.items.len - max_bytes - 1 ..];
            std.mem.copyForwards(u8, self.bytes.items[0..rest.len], rest);
            self.bytes.items.len = rest.len;
            self.truncated = true;
        }
    }

    fn finish(self: *Tail) Text {
        const bytes = self.bytes.items;
        var start = bytes.len -| max_bytes;
        if (start != 0) {
            // Prefer complete lines. Keep the UTF-8 suffix for one huge line.
            if (bytes[start - 1] != '\n') {
                if (std.mem.findScalar(u8, bytes[start..], '\n')) |pos| {
                    start += pos + 1;
                } else while (start < bytes.len and bytes[start] & 0xc0 == 0x80) {
                    start += 1;
                }
            }
        }
        var lines: usize = 1;
        var i = bytes.len;
        while (i > start) {
            i -= 1;
            if (bytes[i] == '\n') {
                if (lines == max_lines) {
                    start = i + 1;
                    break;
                }
                lines += 1;
            }
        }
        self.truncated = self.truncated or start != 0;
        return bytes[start..];
    }
};

const Output = struct {
    run: *consult.Run,
    tail: Tail = .{},
    sent: usize = 0,

    fn push(self: *Output, data: Text) !void {
        if (data.len == 0) return;
        try self.tail.append(self.run.arena.allocator(), data);
        // A noisy command must not fill the client's queue. The end event
        // supplies the authoritative tail even when the live preview filled up.
        if (self.sent > max_bytes) return;
        const chunk = @import("../session/journal.zig").utf8Prefix(data, max_bytes - self.sent);
        if (chunk.len != 0) self.run.progress(.{ .@"consult.bash.delta" = .{ .text = chunk } });
        self.sent += data.len;
        if (self.sent > max_bytes) self.run.progress(.{ .@"consult.bash.delta" = .{ .text = "\n[Live preview limited. Waiting for the final tail…]" } });
    }
};

// stdout and stderr can independently split a code point or color sequence.
const Pipe = struct {
    output: *Output,
    pending: [4]u8 = undefined,
    len: usize = 0,
    escape: enum { none, esc, csi, osc, osc_escape } = .none,

    fn write(ctx: *anyopaque, data: Text) !void {
        const self: *Pipe = @ptrCast(@alignCast(ctx));
        const a = self.output.run.s.allocator;
        var clean: std.ArrayList(u8) = .empty;
        defer clean.deinit(a);
        try self.decode(a, data, &clean);
        try self.output.push(clean.items);
    }

    fn decode(self: *Pipe, a: Allocator, data: Text, clean: *std.ArrayList(u8)) !void {
        for (data) |byte| {
            if (self.len != 0) {
                if (byte & 0xc0 == 0x80) {
                    self.pending[self.len] = byte;
                    self.len += 1;
                    if (self.len == try std.unicode.utf8ByteSequenceLength(self.pending[0])) {
                        const raw = self.pending[0..self.len];
                        self.len = 0;
                        const cp = std.unicode.utf8Decode(raw) catch {
                            try clean.appendSlice(a, "�");
                            continue;
                        };
                        if (cp >= 0xa0 and !(cp >= 0xfff9 and cp <= 0xfffb)) try clean.appendSlice(a, raw);
                    }
                    continue;
                }
                self.len = 0;
                try clean.appendSlice(a, "�");
            }
            switch (self.escape) {
                .esc => self.escape = switch (byte) {
                    '[' => .csi,
                    ']' => .osc,
                    else => .none,
                },
                .csi => if (byte >= 0x40 and byte <= 0x7e) {
                    self.escape = .none;
                },
                .osc => if (byte == 7) {
                    self.escape = .none;
                } else if (byte == 27) {
                    self.escape = .osc_escape;
                },
                .osc_escape => self.escape = if (byte == '\\') .none else .osc,
                .none => switch (byte) {
                    27 => self.escape = .esc,
                    '\n', '\t', 32...126 => try clean.append(a, byte),
                    0xc2...0xf4 => {
                        self.pending[0] = byte;
                        self.len = 1;
                    },
                    0x80...0xc1, 0xf5...0xff => try clean.appendSlice(a, "�"),
                    else => {},
                },
            }
        }
    }
};

test "side Bash sanitizes split ANSI and UTF-8 and quotes nonzero results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pipe: Pipe = .{ .output = undefined };
    var clean: std.ArrayList(u8) = .empty;
    try pipe.decode(a, "\x1b[3", &clean);
    try pipe.decode(a, "2m\xe4\xb8", &clean);
    try pipe.decode(a, "\xad\x1b[0m\r\n\xff\x00", &clean);
    try std.testing.expectEqualStrings("中\n�", clean.items);
    try std.testing.expectEqualStrings("````\n```\n````\n\nCommand exited with code 3\n\n[Output truncated.]", try seed(a, "```\n", 3, true));
}

test "side Bash keeps the last 2000 lines within 50 KiB" {
    var tail: Tail = .{};
    defer tail.bytes.deinit(std.testing.allocator);
    try tail.bytes.appendNTimes(std.testing.allocator, 'x', 3 * max_bytes);
    try tail.append(std.testing.allocator, "\n");
    for (0..2001) |_| try tail.append(std.testing.allocator, "a\n");
    try tail.append(std.testing.allocator, "tail");
    const text = tail.finish();
    try std.testing.expect(tail.truncated);
    try std.testing.expectEqual(1999, std.mem.countScalar(u8, text, '\n'));
    try std.testing.expect(std.mem.endsWith(u8, text, "tail"));
}
