//! Factory command data encoding, offline validator and terminal approvals.
const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("../../core/protocol/wire.zig");
const Ctx = core.Context;
const Value = std.json.Value;
const eq = core.eq;

pub const help =
    "  pylon-agent factory validate PATH [--params JSON] [--json]   Check a local machine.toml offline\n" ++
    "  pylon-agent factory run PATH [--params JSON] [--json]        Run a local agent workflow in a new session";

pub const Options = struct {
    command: []const u8 = "",
    path: []const u8 = "",
    params: ?[]const u8 = null,
    json: bool = false,
    help: bool = false,
};

pub fn parse(ctx: *Ctx, args: []const []const u8) !Options {
    var result: Options = .{};
    var n: usize = 0;
    var positional = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!positional and eq(arg, "--")) {
            positional = true;
        } else if (!positional and eq(arg, "--json")) {
            result.json = true;
        } else if (!positional and (eq(arg, "--help") or eq(arg, "-h"))) {
            result.help = true;
        } else if (!positional and eq(arg, "--params")) {
            i += 1;
            if (i == args.len or (args[i].len > 1 and args[i][0] == '-')) return ctx.fail("--params requires a JSON object");
            result.params = args[i];
        } else if (!positional and std.mem.startsWith(u8, arg, "--params=")) {
            result.params = arg[9..];
        } else if (!positional and std.mem.startsWith(u8, arg, "-")) {
            return ctx.fail("Unknown factory option");
        } else {
            switch (n) {
                0 => result.command = arg,
                1 => result.path = arg,
                else => {},
            }
            n += 1;
        }
    }
    if (!result.help and (n != 2 or result.path.len == 0 or (!eq(result.command, "validate") and !eq(result.command, "run")))) return ctx.fail(help);
    return result;
}

pub fn request(ctx: *Ctx, opts: Options) ![]const u8 {
    if (opts.params) |raw| validateParams(ctx.allocator, raw) catch |err| return ctx.fail(switch (err) {
        error.InvalidParams => "--params expects a JSON object",
        else => "Invalid JSON in --params",
    });
    return buildRequest(ctx.allocator, try core.path(ctx, opts.path), opts.params);
}

fn validateParams(a: std.mem.Allocator, raw: []const u8) !void {
    const value = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .parse_numbers = false, .duplicate_field_behavior = .use_last });
    if (value != .object) return error.InvalidParams;
}

fn buildRequest(a: std.mem.Allocator, path: []const u8, params: ?[]const u8) ![]const u8 {
    const encoded_path = try core.stringify(a, path);
    // Keep original JSON number tokens: Python must see exact integers.
    return if (params) |raw| std.fmt.allocPrint(a, "{{\"path\":{s},\"params\":{s}}}", .{ encoded_path, raw }) else std.fmt.allocPrint(a, "{{\"path\":{s}}}", .{encoded_path});
}

pub fn prompt(a: std.mem.Allocator, request_json: []const u8) ![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const encoded = try a.alloc(u8, encoder.calcSize(request_json.len));
    _ = encoder.encode(encoded, request_json);
    return std.fmt.allocPrint(a, "!await rlm.factory._run_cli(__import__('json').loads(__import__('base64').b64decode('{s}')))", .{encoded});
}

/// Python consumes the full request before writing output; drain stdout and
/// stderr together so validation errors cannot deadlock a piped invocation.
fn validatorProcess(a: std.mem.Allocator, io: std.Io, argv: []const []const u8, input: []const u8) !std.process.RunResult {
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

pub fn validate(ctx: *Ctx, input: []const u8) !Value {
    const script = try std.fs.path.join(ctx.allocator, &.{ std.fs.path.dirname(ctx.paths.python) orelse ".", "factory_validate.py" });
    const result = try validatorProcess(ctx.allocator, ctx.io, &.{ "python3", "-I", "-S", script }, input);
    if (!result.term.success()) {
        const diagnostic = std.mem.trim(u8, result.stderr, " \t\r\n");
        if (diagnostic.len != 0) return ctx.fail(diagnostic);
        return ctx.fail(try std.fmt.allocPrint(ctx.allocator, "Factory validator exited with {s} {d}", .{ @tagName(result.term), switch (result.term) {
            .exited => |code| @as(u32, code),
            .signal => |sig| @backingInt(sig),
            else => 0,
        } }));
    }
    return std.json.parseFromSliceLeaky(Value, ctx.allocator, result.stdout, .{}) catch return ctx.fail("Factory validator returned invalid JSON");
}

fn joined(ctx: *Ctx, value: Value) ![]const u8 {
    if (value != .array) return "";
    var parts: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |part| if (part == .string) try parts.append(ctx.allocator, part.string);
    return std.mem.join(ctx.allocator, ", ", parts.items);
}

pub fn printPlan(ctx: *Ctx, plan: Value, json: bool) !void {
    if (json) return ctx.print("{s}\n", .{try core.stringify(ctx.allocator, plan)});
    try ctx.print("Valid machine: {s}\n", .{core.text(plan, "name")});
    const deps = core.field(plan, "dependencies");
    if (deps == .object) {
        var it = deps.object.iterator();
        while (it.next()) |entry| {
            const after = try joined(ctx, entry.value_ptr.*);
            try ctx.print("  {s}  {s}{s}\n", .{ entry.key_ptr.*, if (after.len > 0) "after " else "(entry)", after });
        }
    }
    const required = try joined(ctx, core.field(plan, "required_params"));
    if (required.len > 0) try ctx.print("Required parameters: {s}\n", .{required});
    try ctx.print("Limits: {s}\n", .{try core.stringify(ctx.allocator, core.field(plan, "limits"))});
}

pub fn printReport(ctx: *Ctx, report: Value, id: []const u8, json: bool) !void {
    if (json) {
        var copy = report;
        if (copy != .object) return ctx.fail("Invalid Factory report");
        try copy.object.put(ctx.allocator, "session_id", .{ .string = id });
        return ctx.print("{s}\n", .{try core.stringify(ctx.allocator, copy)});
    }
    const reason = core.text(report, "reason");
    try ctx.print("{s}: {s}", .{ core.text(report, "name"), core.text(report, "status") });
    if (reason.len > 0) try ctx.print(" ({s})", .{reason});
    try ctx.out("\n");
    const states = core.field(report, "states");
    if (states != .object) return;
    var it = states.object.iterator();
    while (it.next()) |entry| {
        const row = entry.value_ptr.*;
        const child_id = core.text(row, "id");
        try ctx.print("  {s}  {s}{s}{s}\n", .{ entry.key_ptr.*, core.text(row, "status"), if (child_id.len != 0) "  " else "", child_id });
        const result = if (core.text(row, "error").len != 0) core.text(row, "error") else core.text(row, "result");
        if (result.len != 0) try ctx.print("{s}\n", .{result});
    }
}

/// One terminal question at a time, while the main loop keeps consuming daemon
/// events. Cancellation stops the stdin read and never grants a pending action.
pub const Approvals = struct {
    const Question = struct { call_id: []const u8, pretty: []const u8 };

    ctx: *Ctx,
    interactive: bool,
    stopped: bool = false,
    queue: std.ArrayList(Question) = .empty,
    active: ?Question = null,
    ready: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(anyerror!bool) = null,

    pub fn init(ctx: *Ctx, interactive: bool) Approvals {
        return .{ .ctx = ctx, .interactive = interactive };
    }
    pub fn deinit(self: *Approvals) void {
        self.cancel();
    }
    pub fn cancel(self: *Approvals) void {
        self.stopped = true;
        if (self.future) |*future| {
            _ = future.cancel(self.ctx.io) catch false;
        }
        self.future = null;
        self.active = null;
        self.queue.clearRetainingCapacity();
    }
    pub fn request(self: *Approvals, conn: *core.Connection, payload: Value) !void {
        if (self.stopped) return;
        const decoded = wire.decodeEvent(self.ctx.allocator, .@"approval.request", payload) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        const call_id = if (decoded) |event| event.@"approval.request".call_id else core.text(payload, "call_id");
        if (!self.interactive) {
            try self.ctx.err("Rejected approval request in headless mode\n");
            try conn.sendCommand(.{ .@"approval.resolve" = .{ .call_id = call_id, .decision = .reject, .feedback = "No interactive approval in headless mode" } });
            return;
        }
        // Keep the original field order, optional fields and extensions in the question.
        try self.queue.append(self.ctx.allocator, .{
            .call_id = try self.ctx.allocator.dupe(u8, call_id),
            .pretty = try std.json.Stringify.valueAlloc(self.ctx.allocator, payload, .{ .whitespace = .indent_2 }),
        });
        try self.start();
    }
    fn start(self: *Approvals) !void {
        if (self.future != null or self.queue.items.len == 0 or self.stopped) return;
        const payload = self.queue.orderedRemove(0);
        try self.ctx.err(payload.pretty);
        try self.ctx.err("\nAllow this action once? [y/N] ");
        self.active = payload;
        self.ready.store(false, .release);
        self.future = try std.Io.concurrent(self.ctx.io, readAnswer, .{ self.ctx.io, &self.ready });
    }
    pub fn poll(self: *Approvals, conn: *core.Connection) !void {
        if (self.stopped or !self.ready.load(.acquire)) return;
        if (self.future) |*future| {
            const allow = future.await(self.ctx.io) catch false;
            self.future = null;
            try conn.sendCommand(.{ .@"approval.resolve" = .{ .call_id = self.active.?.call_id, .decision = if (allow) .allow else .reject } });
            self.active = null;
            try self.start();
        }
    }
};

fn readAnswer(io: std.Io, ready: *std.atomic.Value(bool)) anyerror!bool {
    defer ready.store(true, .release);
    var answer: [8]u8 = undefined;
    var len: usize = 0;
    var overflow = false;
    while (true) {
        var byte: [1]u8 = undefined;
        const n = try std.Io.File.stdin().readStreaming(io, &.{&byte});
        if (n == 0 or byte[0] == '\n') break;
        if (len == 0 and std.ascii.isWhitespace(byte[0])) continue;
        if (len < answer.len) {
            answer[len] = byte[0];
            len += 1;
        } else overflow = true;
    }
    return !overflow and approved(answer[0..len]);
}

fn approved(answer: []const u8) bool {
    const trimmed = std.mem.trim(u8, answer, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "y") or std.ascii.eqlIgnoreCase(trimmed, "yes");
}

test "Factory requests preserve number tokens and quote paths as data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "{\"number\":123456789012345678901234567890,\"float\":1.25e1000}";
    try validateParams(a, raw);
    // JSON.parse accepts duplicate object keys; preserve the original request
    // and let Python apply the same last-value-wins semantics.
    try validateParams(a, "{\"topic\":\"first\",\"topic\":\"last\"}");
    const request_json = try buildRequest(a, "/tmp/quoted ' machine", raw);
    try std.testing.expect(std.mem.indexOf(u8, request_json, raw) != null);
    const py = try prompt(a, request_json);
    try std.testing.expect(std.mem.indexOf(u8, py, "quoted") == null);
    const base64_start = std.mem.indexOf(u8, py, "b64decode('").? + "b64decode('".len;
    const encoded = py[base64_start .. py.len - 4];
    const decoded = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
    try std.base64.standard.Decoder.decode(decoded, encoded);
    try std.testing.expectEqualStrings(request_json, decoded);
    try std.testing.expectError(error.InvalidParams, validateParams(a, "[]"));
    try std.testing.expectError(error.InvalidParams, validateParams(a, "null"));
}

test "Factory approval accepts only affirmative answers" {
    try std.testing.expect(approved(" YeS \r"));
    try std.testing.expect(approved("y"));
    try std.testing.expect(!approved(""));
    try std.testing.expect(!approved("yes please"));
    try std.testing.expect(!approved("no"));
}

test "Factory validator subprocess uses isolated Python and drains both outputs" {
    const a = std.testing.allocator;
    const result = try validatorProcess(a, std.testing.io, &.{ "python3", "-I", "-S", "-c", "import sys; data=sys.stdin.read(); print(data); print('diagnostic', file=sys.stderr); assert sys.flags.isolated and sys.flags.no_site" }, "quoted ' request");
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    try std.testing.expect(result.term.success());
    try std.testing.expectEqualStrings("quoted ' request\n", result.stdout);
    try std.testing.expectEqualStrings("diagnostic\n", result.stderr);
}

test "Factory params reject missing option values before building a request" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx: Ctx = .{
        .allocator = a,
        .io = std.testing.io,
        .env = &env,
        .paths = .{ .home = "", .socket = "", .workspace = "/tmp", .binary = "", .python = "" },
        .mute_errors = true,
    };
    for ([_][]const []const u8{ &.{ "run", "machine", "--params" }, &.{ "run", "machine", "--params", "--json" } }) |args| {
        try std.testing.expectError(error.CommandFailed, parse(&ctx, args));
        try std.testing.expectEqualStrings("--params requires a JSON object", ctx.last_error.?);
    }
    const opts = try parse(&ctx, &.{ "run", "machine", "--params={}", "--json" });
    try std.testing.expect(opts.json);
    try std.testing.expectEqualStrings("{}", opts.params.?);
}
