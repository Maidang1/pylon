//! Factory command data encoding, offline validator and terminal approvals.
const std = @import("std");
const core = @import("../shared/client.zig");
const wire = @import("../../core/protocol/wire.zig");
const Ctx = core.Context;
const Value = std.json.Value;
const eq = core.eq;

pub const help =
    "  pylon-agent factory list [--json]                                  List local and bundled machines offline\n" ++
    "  pylon-agent factory validate NAME|PATH [--params JSON] [--json]    Check a machine offline\n" ++
    "  pylon-agent factory compile NAME|PATH [--param NAME=VALUE]...      Print the JSON spec (use NAME=@FILE to read a value)\n" ++
    "  pylon-agent factory convert MACHINE.md|NAME --out DIR [--json]     Create a new machine directory\n" ++
    "  pylon-agent factory import PATH [--json]                           Add a MACHINE.md to your library\n" ++
    "  pylon-agent factory export NAME --out FILE [--json]                Copy a library MACHINE.md\n" ++
    "  pylon-agent factory run NAME|PATH [--params JSON] [--json]         Run a local agent workflow in a new session\n" ++
    "  pylon-agent factory start NAME|PATH [--params JSON] [--json]\n" ++
    "  pylon-agent factory runs | status|graph|watch|stop|resume RUN_ID [--json]";

pub const Options = struct {
    command: []const u8 = "",
    path: []const u8 = "",
    params: ?[]const u8 = null,
    bindings: []const []const u8 = &.{},
    out: ?[]const u8 = null,
    json: bool = false,
    help: bool = false,
};

pub fn parse(ctx: *Ctx, args: []const []const u8) !Options {
    var result: Options = .{};
    var bindings: std.ArrayList([]const u8) = .empty;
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
        } else if (!positional and (eq(arg, "--param") or eq(arg, "--out"))) {
            i += 1;
            const binding = eq(arg, "--param");
            if (i == args.len or args[i].len == 0 or std.mem.startsWith(u8, args[i], "-"))
                return ctx.fail(if (binding) "--param requires name=value" else "--out requires a path");
            if (binding) {
                try bindings.append(ctx.allocator, args[i]);
            } else {
                if (result.out != null) return ctx.fail("--out is given twice");
                result.out = args[i];
            }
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
    if (result.help) return result;
    result.bindings = bindings.items;
    if (bindings.items.len > 0 and !eq(result.command, "compile")) return ctx.fail("--param is only valid for factory compile");
    const needs_out = eq(result.command, "convert") or eq(result.command, "export");
    if (needs_out != (result.out != null)) return ctx.fail(if (needs_out) "--out requires a path" else "--out is only valid for factory convert or export");
    if (eq(result.command, "list")) {
        if (n != 1 or result.params != null) return ctx.fail("Usage: pylon-agent factory list [--json]");
    } else if (@import("factory_runs.zig").accepts(result.command)) {
        const list = eq(result.command, "runs");
        if (n != @as(usize, if (list) 1 else 2) or (!list and result.path.len == 0)) return ctx.fail(help);
        if (!eq(result.command, "start") and result.params != null) return ctx.fail("--params is only valid for factory start, run or validate");
    } else if (isLibraryCommand(result.command)) {
        if (n != 2 or result.path.len == 0 or result.params != null) return ctx.fail(help);
        if (eq(result.command, "compile") and result.json) return ctx.fail("Usage: pylon-agent factory compile NAME|PATH [--param NAME=VALUE]...");
    } else if (n != 2 or result.path.len == 0 or (!eq(result.command, "validate") and !eq(result.command, "run"))) return ctx.fail(help);
    return result;
}

const factory = @import("../shared/factory.zig");
pub const prompt = factory.prompt;
const validatorProcess = factory.validatorProcess;
const validateParams = factory.validateParams;

pub fn isLibraryCommand(command: []const u8) bool {
    return eq(command, "compile") or eq(command, "convert") or eq(command, "import") or eq(command, "export");
}

pub fn request(ctx: *Ctx, opts: Options) ![]const u8 {
    if (eq(opts.command, "list")) return factory.listRequest(ctx.allocator, ctx.paths.workspace, ctx.paths.home);
    if (isLibraryCommand(opts.command)) return core.stringify(ctx.allocator, .{
        .command = opts.command,
        .path = opts.path,
        .out = opts.out,
        .bindings = opts.bindings,
        .workspace = ctx.paths.workspace,
        .home = ctx.paths.home,
    });
    return factory.machineRequest(ctx.allocator, opts.path, opts.params, ctx.paths.workspace, ctx.paths.home) catch |err| return ctx.fail(switch (err) {
        error.InvalidParams => "--params expects a JSON object",
        error.OutOfMemory => return err,
        else => "Invalid JSON in --params",
    });
}

fn offline(ctx: *Ctx, input: []const u8) ![]const u8 {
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
    return result.stdout;
}

pub fn validate(ctx: *Ctx, input: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, ctx.allocator, try offline(ctx, input), .{}) catch return ctx.fail("Factory validator returned invalid JSON");
}

pub fn libraryCommand(ctx: *Ctx, opts: Options) !u8 {
    const input = try request(ctx, opts);
    // Preserve exact integers and @file contents in the compiled JSON.
    if (eq(opts.command, "compile")) {
        const raw = try offline(ctx, input);
        const spec = std.json.parseFromSliceLeaky(Value, ctx.allocator, raw, .{ .parse_numbers = false }) catch return ctx.fail("Factory compiler returned invalid JSON");
        if (core.field(spec, "states") != .array and core.field(spec, "nodes") != .array) return ctx.fail("Invalid Factory spec");
        try ctx.out(raw);
        return 0;
    }
    const result = try validate(ctx, input);
    const name = core.text(result, "name");
    const path = core.text(result, "path");
    const ok = core.field(result, "ok");
    if (ok != .bool or !ok.bool or name.len == 0 or path.len == 0) return ctx.fail("Invalid Factory library response");
    if (opts.json) {
        try ctx.print("{s}\n", .{try core.stringify(ctx.allocator, result)});
    } else if (eq(opts.command, "import")) {
        try ctx.print("Imported {s} into {s}.\n", .{ name, path });
    } else if (eq(opts.command, "export")) {
        try ctx.print("Exported {s} to {s} (from library).\n", .{ name, path });
    } else {
        const files = core.field(result, "files");
        if (files != .array) return ctx.fail("Invalid Factory conversion response");
        try ctx.print("Converted {s} to {s} ({d} files).\n", .{ name, path, files.array.items.len });
        try ctx.out("Review the original output instructions in the prompts. The generated Outputs section now asks for rlm.factory.emit.\n");
    }
    return 0;
}

fn joined(ctx: *Ctx, value: Value) ![]const u8 {
    if (value != .array) return "";
    var parts: std.ArrayList([]const u8) = .empty;
    for (value.array.items) |part| if (part == .string) try parts.append(ctx.allocator, part.string);
    return std.mem.join(ctx.allocator, ", ", parts.items);
}

pub fn printLibrary(ctx: *Ctx, library: Value, json: bool) !void {
    const warnings = core.field(library, "warnings");
    if (warnings == .array) {
        for (warnings.array.items) |warning| {
            if (warning == .string) try ctx.err(try std.fmt.allocPrint(ctx.allocator, "Warning: {s}\n", .{warning.string}));
        }
    }
    const machines = core.field(library, "machines");
    if (machines != .array) return ctx.fail("Invalid Factory library response");
    if (json) return ctx.print("{s}\n", .{try core.stringify(ctx.allocator, library)});
    if (machines.array.items.len == 0) return ctx.out("No machines in the library.\n");
    for (machines.array.items) |machine| {
        try ctx.print("{s}  {s}  {s}\n", .{ core.text(machine, "name"), core.text(machine, "source"), core.text(machine, "description") });
    }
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
            const spec = core.field(core.field(plan, "foreach"), entry.key_ptr.*);
            if (spec == .object) try ctx.print("    foreach {s} · max {d}\n", .{ core.text(spec, "over"), core.integer(spec, "max") });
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
        const group = core.field(row, "foreach");
        if (group == .object) {
            const total = core.integer(group, "total");
            const omitted = core.integer(group, "truncated");
            try ctx.print("    foreach {s} · selected {d}/{d}", .{ core.text(group, "over"), total - omitted, total });
            if (omitted > 0) try ctx.print(" · {d} skipped by foreach.max", .{omitted});
            try ctx.out("\n");
            const instances = core.field(row, "instances");
            if (instances == .array) {
                for (instances.array.items) |instance| {
                    const id_text = core.text(instance, "id");
                    if (id_text.len > 0) try ctx.print("    [{d}] {s}  {s}\n", .{ core.integer(instance, "index"), id_text, core.text(instance, "status") });
                }
            }
        }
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
    const request_json = try factory.machineRequest(a, "/tmp/quoted ' machine", raw, "/ws", "/home");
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
    try std.testing.expectError(error.InvalidParams, factory.machineRequest(a, "/tmp/dir", "false", "/ws", "/home"));
    const target = try std.json.parseFromSliceLeaky(Value, a, try factory.machineRequest(a, "/tmp/dir", "{\"n\":1}", "/ws", "/home"), .{});
    try std.testing.expectEqualStrings("/tmp/dir", core.text(target, "path"));
    try std.testing.expectEqual(@as(i64, 1), core.integer(core.field(target, "params"), "n"));
}

test "Factory list is offline and name requests retain their workspace and home" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx: Ctx = .{
        .allocator = a,
        .io = std.testing.io,
        .env = &env,
        .paths = .{ .home = "/tmp/home", .socket = "", .workspace = "/tmp/project", .binary = "", .python = "" },
        .mute_errors = true,
    };
    const opts = try parse(&ctx, &.{ "list", "--json" });
    try std.testing.expect(opts.json);
    const listing = try std.json.parseFromSliceLeaky(Value, a, try request(&ctx, opts), .{});
    try std.testing.expectEqualStrings("list", core.text(listing, "command"));
    try std.testing.expectEqualStrings(ctx.paths.workspace, core.text(listing, "workspace"));
    try std.testing.expectEqualStrings(ctx.paths.home, core.text(listing, "home"));
    try std.testing.expectError(error.CommandFailed, parse(&ctx, &.{ "list", "unexpected" }));
    try std.testing.expectError(error.CommandFailed, parse(&ctx, &.{ "list", "--params", "{}" }));
    for ([_][]const u8{ "validate", "run" }) |command| {
        for ([_][]const u8{ "review", "./review", "/tmp/quoted ' machine/machine.toml" }) |path| {
            const action = try parse(&ctx, &.{ command, path, "--params", "{\"n\":42}" });
            const value = try std.json.parseFromSliceLeaky(Value, a, try request(&ctx, action), .{});
            try std.testing.expectEqualStrings(path, core.text(value, "path"));
            try std.testing.expectEqualStrings(ctx.paths.workspace, core.text(value, "workspace"));
            try std.testing.expectEqualStrings(ctx.paths.home, core.text(value, "home"));
            try std.testing.expectEqual(@as(i64, 42), core.integer(core.field(value, "params"), "n"));
        }
    }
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

test "Factory offline library commands keep bindings as data and reject misplaced flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var ctx: Ctx = .{
        .allocator = a,
        .io = std.testing.io,
        .env = &env,
        .paths = .{ .home = "/tmp/home", .socket = "", .workspace = "/tmp/project", .binary = "", .python = "" },
        .mute_errors = true,
    };
    const opts = try parse(&ctx, &.{ "compile", "--param", "task=@a b", "./dir", "--param", "label=a=b" });
    const value = try std.json.parseFromSliceLeaky(Value, a, try request(&ctx, opts), .{});
    try std.testing.expectEqualStrings("compile", core.text(value, "command"));
    const bindings = core.field(value, "bindings").array.items;
    try std.testing.expectEqualStrings("task=@a b", bindings[0].string);
    try std.testing.expectEqualStrings("label=a=b", bindings[1].string);
    for ([_][]const u8{ "convert", "export" }) |action| {
        const save = try parse(&ctx, &.{ action, "review", "--out", "file ' x", "--json" });
        try std.testing.expect(save.json);
        try std.testing.expectEqualStrings("file ' x", save.out.?);
        try std.testing.expectError(error.CommandFailed, parse(&ctx, &.{ action, "review" }));
    }
    for ([_][]const []const u8{
        &.{ "import", "source", "--out", "path" }, &.{ "compile", "a", "--json" },
        &.{ "compile", "a", "--param" },           &.{ "compile", "a", "--params", "{}" },
        &.{ "export", "a", "--out", "--json" },    &.{ "run", "a", "--param", "n=42" },
    }) |args| try std.testing.expectError(error.CommandFailed, parse(&ctx, args));
}
