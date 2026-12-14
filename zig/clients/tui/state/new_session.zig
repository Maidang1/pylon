const std = @import("std");
const commands = @import("state_commands.zig");
const j = @import("state_json.zig");
const trim = @import("../../../core/text.zig").trim;
const S = []const u8;
const eq = std.mem.eql;

pub const Options = struct { name: ?S = null, prompt: ?S = null, factory: bool = false };
pub const usage = "Usage: /new [--name \"session name\" --] [prompt]";

pub fn parse(args: S) !Options {
    if (args.len == 0) return .{};
    if (args[0] != '-') return .{ .prompt = args };
    const first = commands.words(args);
    var rest = args;
    var opts: Options = .{};
    if (eq(u8, first.first, "--name")) {
        rest = first.rest;
        if (rest.len == 0 or rest[0] == '-') return error.MissingName;
        if (rest[0] == '"' or rest[0] == '\'') {
            const end = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return error.UnclosedName;
            opts.name = rest[1..end];
            rest = rest[end + 1 ..];
            if (rest.len != 0 and !std.ascii.isWhitespace(rest[0])) return error.ExpectedSeparator;
            rest = trim(rest);
        } else {
            const token = commands.words(rest);
            opts.name = token.first;
            rest = token.rest;
        }
        if (trim(opts.name.?).len == 0 or std.mem.indexOfAny(u8, opts.name.?, "\r\n") != null) return error.InvalidName;
        if (rest.len == 0) return opts;
    }
    const divider = commands.words(rest);
    if (!eq(u8, divider.first, "--") or divider.rest.len == 0) return error.ExpectedPrompt;
    opts.prompt = divider.rest;
    return opts;
}

// The old session arena is discarded on attach. Keep the launch request
// separate and submit only after the exact new root has acknowledged it.
pub const Pending = struct {
    id: [32]u8,
    name: ?S,
    prompt: ?S,
    factory: bool,
    phase: enum { attaching, snapshot, rename } = .attaching,
};

pub fn clear(s: anytype) void {
    const request = s.new_session orelse return;
    if (request.name) |name| s.allocator.free(name);
    if (request.prompt) |prompt| s.allocator.free(prompt);
    s.new_session = null;
}

pub fn begin(s: anytype, opts: Options) !void {
    if (s.new_session != null) return s.notice("Waiting for the previous session to open.");
    if (opts.name == null and opts.prompt == null) return s.request("session.create", .{ .title = "New PTC Session" });
    const io = s.io orelse return s.notice("No terminal connection.");
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const name = if (opts.name) |name| try s.allocator.dupe(u8, name) else null;
    errdefer if (name) |value| s.allocator.free(value);
    const prompt = if (opts.prompt) |prompt| try s.allocator.dupe(u8, prompt) else null;
    errdefer if (prompt) |value| s.allocator.free(value);
    const id = std.fmt.bytesToHex(bytes, .lower);
    try s.request("session.create", .{ .session_id = &id, .title = name orelse "New PTC Session", .factory_cli = opts.factory });
    s.new_session = .{ .id = id, .name = name, .prompt = prompt, .factory = opts.factory };
}

pub fn attached(s: anytype) void {
    if (s.new_session) |*req| {
        if (req.phase != .attaching or !eq(u8, &req.id, s.session_id)) return clear(s);
        req.phase = .snapshot;
    }
}

pub fn ready(s: anytype, payload: j.Value, renamed: bool) !void {
    const req = if (s.new_session) |*v| v else return;
    if (req.phase == .attaching or (req.phase == .rename) != renamed) return;
    if (!renamed) {
        if (req.factory and !j.flag(payload, "factory_cli")) {
            clear(s);
            return s.notice("Restart pylond to run Factory machines.");
        }
        if (req.name) |name| {
            // An explicit rename keeps the first prompt from replacing the name.
            req.phase = .rename;
            return s.request("session.rename", .{ .title = name });
        }
    }
    defer clear(s);
    const prompt = req.prompt orelse return;
    if (s.busy or s.pending_turn) return s.notice("The new session is already busy. Initial prompt was not sent.");
    if (req.factory) {
        try s.request("prompt.submit", .{ .text = prompt });
    } else {
        try s.request("prompt.submit", .{ .text = prompt, .literal = true, .web_search = s.web_search });
    }
    s.pending_turn = true;
}

test "new parses a quoted title and a literal prompt" {
    const opts = try parse("--name 'CLI audit' -- --debug text\n  next");
    try std.testing.expectEqualStrings("CLI audit", opts.name.?);
    try std.testing.expectEqualStrings("--debug text\n  next", opts.prompt.?);
    try std.testing.expectEqualStrings("only", (try parse("--name only")).name.?);
    try std.testing.expectEqualStrings("plain prompt", (try parse("plain prompt")).prompt.?);
    try std.testing.expectError(error.ExpectedPrompt, parse("--name x next"));
    try std.testing.expectError(error.UnclosedName, parse("--name 'oops"));
    try std.testing.expectError(error.InvalidName, parse("--name \"  \""));
    try std.testing.expectError(error.ExpectedPrompt, parse("--"));
}
