const std = @import("std");
const schedulerFor = @import("../agent/rlm/runtime_scheduler.zig").forRuntime;
const frames = @import("../../core/protocol/frames.zig");
const policy = @import("../policy/policy.zig");
const diff = @import("../../core/diff.zig");
const shell = @import("../../core/process.zig");
const spans = @import("../session/spans.zig");
const sandbox = @import("../policy/sandbox/sandbox.zig");
const atomicCreateFile = @import("../../core/fs.zig").atomicCreateFile;
const atomicWriteFile = @import("../../core/fs.zig").atomicWriteFile;
const Session = @import("../session/session.zig").Session;
const skills_mod = @import("../extensibility/harness/skills.zig");
const tool_use = @import("../extensibility/hooks/tool_use.zig");
const wire = @import("../../core/protocol/tool_events.zig");

const Allocator = std.mem.Allocator;

const MAX_READ_BYTES = 4 * 1024 * 1024;
/// Existing files may be rewritten or edited up to this size (diff/approval needs content).
const MAX_EDIT_FILE_BYTES = 64 * 1024 * 1024;
const MAX_GLOB_RESULTS = 500;
const MAX_SEARCH_MATCHES = 200;
const MAX_SEARCH_PER_FILE = 50;

pub const Outcome = union(enum) {
    /// Owned JSON value returned to Python.
    ok: []u8,
    /// Owned error message (raised as HostCallError in Python).
    err: []u8,
    /// Owned MCP tool error message (raised as McpToolError in Python).
    mcp_err: []u8,

    pub fn deinit(self: *Outcome, allocator: Allocator) void {
        switch (self.*) {
            .ok, .err, .mcp_err => |s| allocator.free(s),
        }
    }
};

const Ctx = struct {
    s: *Session,
    a: Allocator,
    io: std.Io,
    token: *shell.CancelToken,
    args: std.json.ObjectMap,
    requested: ?std.json.ObjectMap = null,
    exec_id: ?[]const u8 = null,
    host_span_id: spans.Id,

    fn str(c: Ctx, key: []const u8) ?[]const u8 {
        return frames.getStringField(c.args, key);
    }

    fn need(c: Ctx, key: []const u8) ![]const u8 {
        return c.str(key) orelse error.MissingArgument;
    }

    fn int(c: Ctx, key: []const u8) ?i64 {
        return frames.getIntField(c.args, key);
    }

    fn flag(c: Ctx, key: []const u8) ?bool {
        return frames.getBoolField(c.args, key);
    }

    fn workspace(c: Ctx) []const u8 {
        return c.s.workspace.path;
    }

    fn resolve(c: Ctx, rel: []const u8) !policy.ResolvedPath {
        return policy.resolvePath(c.a, c.io, c.workspace(), rel);
    }

    fn displayPath(c: Ctx, full: []const u8) []const u8 {
        const ws = std.mem.trimEnd(u8, c.workspace(), "/");
        if (std.mem.startsWith(u8, full, ws) and full.len > ws.len and full[ws.len] == '/') return full[ws.len + 1 ..];
        return full;
    }

    /// A host write outside the workspace or into `.git` does what the sandboxed kernel cannot.
    fn escapesSandbox(c: Ctx, rp: *const policy.ResolvedPath) bool {
        return (!rp.inside or rp.protected_git) and c.s.rt.sandboxProfile(c.s.policy().getMode()) != .none;
    }

    /// Shows workspace-relative paths inside the workspace, and the resolved
    /// real target path when escaping outside or entering `.git` via symlink.
    fn approvalPath(c: Ctx, rp: *const policy.ResolvedPath) []const u8 {
        if (!rp.inside) return rp.real;
        const shown = c.displayPath(rp.full);
        if (rp.protected_git and !std.mem.eql(u8, shown, ".git") and !std.mem.startsWith(u8, shown, ".git/")) {
            return rp.real;
        }
        return shown;
    }

    /// Returns an owned rejection message, or null when allowed. Fails with
    /// error.Interrupted when this call was cancelled while waiting, so an
    /// approval granted after the caller gave up never takes effect.
    fn gate(c: Ctx, req: @import("../session/session.zig").ApprovalRequest) !?[]u8 {
        var r = req;
        r.token = c.token;
        switch (try c.s.requestApproval(r)) {
            .allowed => {
                if (c.token.isCancelled()) return error.Interrupted;
                return null;
            },
            .rejected => |msg| return msg,
        }
    }

    /// Re-resolves a gated path after approval. A directory swapped for a
    /// symlink while the user decided would otherwise move the write outside
    /// the path that was shown (and approved). Returns an owned rejection
    /// message, or null with `out` holding the freshly resolved target.
    fn recheckTarget(c: Ctx, rel: []const u8, approved: *const policy.ResolvedPath, kind: []const u8, out: *policy.ResolvedPath) !?[]u8 {
        out.* = try c.resolve(rel);
        if (out.inside == approved.inside and out.protected_git == approved.protected_git and std.mem.eql(u8, out.real, approved.real)) return null;
        out.deinit(c.a);
        return try std.fmt.allocPrint(c.a, "{s} target changed while awaiting approval: {s}; re-read it and retry", .{ kind, c.approvalPath(approved) });
    }

    fn jsonString(c: Ctx, s: []const u8) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(c.a);
        errdefer aw.deinit();
        try frames.writeJsonString(&aw.writer, s);
        return aw.toOwnedSlice();
    }
};

fn shouldRunToolHooks(tool: []const u8) bool {
    if (@import("remote_services.zig").handles(tool)) return true;
    const hooked = [_][]const u8{
        "fs.read",            "fs.list",       "fs.exists",
        "fs.write",           "edit.create",   "edit.replace",
        "search.glob",        "search.rg",     "sh.run",
        "sh.bg",              "mcp.call",      "rlm.spawn",
        "rlm.gather",         "skills.invoke", "sh.start",
        "rlm.create_session", "harness.edit",
    };
    for (hooked) |h| if (std.mem.eql(u8, tool, h)) return true;
    return false;
}

/// Executes one SDK host call on behalf of `s`'s kernel. Every side effect
/// passes through the session's policy gate.
pub fn dispatch(s: *Session, token: *shell.CancelToken, tool: []const u8, exec_id: ?[]const u8, scratch: Allocator, input: *tool_use.Invocation.Arguments, tool_span_id: ?spans.Id) Outcome {
    const host = spans.Span.begin(s, .HostCall, tool_span_id, tool, null);
    const outcome = tool_use.ToolPipeline.run(.{
        .session = s,
        .token = token,
        .name = tool,
        .input = input,
        .hooks_enabled = shouldRunToolHooks(tool),
    }, scratch, HostExecutor{ .exec_id = exec_id, .host_span_id = host.id }) catch Outcome{ .err = s.allocator.dupe(u8, "OutOfMemory") catch &.{} };
    host.finish(if (token.isCancelled()) .interrupted else if (outcome == .ok) .completed else .failed);
    return outcome;
}

const HostExecutor = struct {
    exec_id: ?[]const u8,
    host_span_id: spans.Id,

    pub const Result = Outcome;

    pub fn blocked(_: HostExecutor, inv: tool_use.Invocation, reason: []const u8) Outcome {
        return .{ .err = inv.session.allocator.dupe(u8, reason) catch &.{} };
    }

    pub fn execute(self: HostExecutor, inv: tool_use.Invocation, post: *?tool_use.ToolPipeline.Response) !Outcome {
        const c = Ctx{
            .s = inv.session,
            .a = inv.session.allocator,
            .io = inv.session.rt.io,
            .token = inv.token,
            .args = inv.input.value,
            .requested = inv.input.original,
            .exec_id = self.exec_id,
            .host_span_id = self.host_span_id,
        };
        const outcome = run(c, inv.name) catch |err| switch (err) {
            error.Interrupted => Outcome{ .err = c.a.dupe(u8, "Interrupted by user") catch &.{} },
            else => Outcome{ .err = std.fmt.allocPrint(c.a, "{s} failed: {s}", .{ inv.name, @errorName(err) }) catch &.{} },
        };
        post.* = .{ .ok = outcome == .ok, .output = switch (outcome) {
            inline else => |v| v,
        } };
        return outcome;
    }
};

fn fail(c: Ctx, comptime fmt: []const u8, fmt_args: anytype) Outcome {
    return .{ .err = std.fmt.allocPrint(c.a, fmt, fmt_args) catch &.{} };
}

fn run(c: Ctx, tool: []const u8) !Outcome {
    const eql = std.mem.eql;
    if (eql(u8, tool, "fs.read")) return fsRead(c);
    if (eql(u8, tool, "fs.list")) return fsList(c);
    if (eql(u8, tool, "fs.exists")) return fsExists(c);
    if (eql(u8, tool, "fs.write")) return writeFile(c, "fs.write");
    if (eql(u8, tool, "edit.create")) return writeFile(c, "edit.create");
    if (eql(u8, tool, "edit.replace")) return editReplace(c);
    if (eql(u8, tool, "search.glob")) return searchGlob(c);
    if (eql(u8, tool, "search.rg")) return searchRg(c);
    const remote = @import("remote_services.zig");
    if (remote.handles(tool)) return remote.run(c.s, c.token, tool, c.args);
    if (eql(u8, tool, "sh.run")) return shRun(c);
    if (eql(u8, tool, "sh.start")) return authorizeTerminal(c);
    if (eql(u8, tool, "sh.bg")) return shBg(c);
    if (eql(u8, tool, "sh.bg_status")) return .{ .ok = try schedulerFor(c.s.rt).statusJson(c.s, try c.need("id")) };
    if (std.mem.startsWith(u8, tool, "rlm.bash.")) return .{ .ok = try @import("bash_notices.zig").call(c.s, tool["rlm.bash.".len..], c.args) };
    if (eql(u8, tool, "compact.run") or eql(u8, tool, "compact.status")) return .{ .ok = try @import("../agent/compaction.zig").kernelCall(c.s, tool, c.args) };
    if (std.mem.startsWith(u8, tool, "goal.") or std.mem.startsWith(u8, tool, "rlm_heartbeat.")) return .{ .ok = try @import("../agent/task_sdk.zig").call(c.s, tool, c.args) };
    const controls = @import("../agent/rlm/session_controls.zig");
    if (eql(u8, tool, "rlm.end_turn")) {
        c.s.turn.end_cell.store(true, .release);
        return .{ .ok = try c.a.dupe(u8, "{\"ended\":true}") };
    }
    if (eql(u8, tool, "rlm.create_session")) {
        if (c.s.parent != null or c.s.factory_cli or c.s.rt.paths.temporary_state != null) return error.ResidentRootRequired;
        var rp = try c.resolve(try optionalStringArg(c, "cwd") orelse ".");
        defer rp.deinit(c.a);
        if (!rp.inside or rp.protected_git) {
            if (try c.gate(.{ .effect = .write, .inside = rp.inside, .protected = rp.protected_git, .kind = "rlm.create_session", .path = c.approvalPath(&rp), .escalate = c.escapesSandbox(&rp), .justification = "Allow a resident session to work in this directory" })) |msg| return .{ .err = msg };
        }
        return .{ .ok = try controls.create(c.s, rp.real, c.args) };
    }
    if (eql(u8, tool, "rlm.find_models")) return .{ .ok = try controls.findModels(c.s, c.str("query") orelse "", try integerArg(c, "limit", 8)) };
    if (eql(u8, tool, "rlm.progress.note")) return .{ .ok = try schedulerFor(c.s.rt).progressNote(c.s, try c.need("message")) };
    if (eql(u8, tool, "rlm.rename")) return .{ .ok = try schedulerFor(c.s.rt).renameSession(c.s, try optionalStringArg(c, "session_id"), try c.need("name")) };
    const factory_runs = @import("../agent/factory_runs.zig");
    if (eql(u8, tool, "rlm.factory.control")) return .{ .ok = try factory_runs.fromKernel(c.s, c.args) };
    if (eql(u8, tool, "rlm.factory.restore")) return .{ .ok = try factory_runs.restore(c.s) };
    if (eql(u8, tool, "rlm.factory.progress")) {
        try factory_runs.progress(c.s, c.args);
        return .{ .ok = try c.a.dupe(u8, "null") };
    }
    if (eql(u8, tool, "rlm.factory.report")) {
        if (!c.s.factory_cli or c.s.parent != null) return error.NotFactoryDriver;
        const report = c.args.get("report") orelse return error.MissingArgument;
        if (report != .object) return error.ExpectedObject;
        const json = try std.json.Stringify.valueAlloc(c.a, report, .{});
        defer c.a.free(json);
        const status = frames.getStringField(report.object, "status") orelse return error.MissingArgument;
        try factory_runs.finish(c.s, report);
        c.s.turn.factory_failed.store(!eql(u8, status, "done"), .release);
        c.s.emitJson(.@"factory.report", json, true);
        return .{ .ok = try c.a.dupe(u8, "null") };
    }
    if (eql(u8, tool, "rlm.factory.context")) return .{ .ok = try schedulerFor(c.s.rt).factoryContext(c.s) };
    if (eql(u8, tool, "rlm.factory.outputs")) return .{ .ok = try schedulerFor(c.s.rt).factoryOutputs(c.s, try c.need("id")) };
    if (eql(u8, tool, "rlm.factory.emit")) {
        const values = c.args.get("values") orelse return error.MissingArgument;
        if (values != .object) return error.ExpectedObject;
        try schedulerFor(c.s.rt).factoryEmit(c.s, values.object);
        return .{ .ok = try c.a.dupe(u8, "null") };
    }
    const family = @import("../agent/rlm/family.zig");
    if (eql(u8, tool, "rlm.session.messages")) return .{ .ok = try family.sessionMessages(c.s, null, c.args) };
    if (eql(u8, tool, "agent_observe.session_messages")) return .{ .ok = try family.sessionMessages(c.s, try c.need("target"), c.args) };
    if (eql(u8, tool, "agent_observe.list")) return .{ .ok = try family.observe(c.s, null, 0, 800) };
    if (eql(u8, tool, "agent_observe.get")) return .{ .ok = try family.observe(c.s, try c.need("target"), 0, 800) };
    if (eql(u8, tool, "agent_observe.recent")) {
        const limit = try integerArg(c, "limit", 8);
        if (limit < 1) return error.InvalidPreviewBounds;
        return .{ .ok = try family.observe(c.s, try c.need("target"), limit, try integerArg(c, "max_chars", 800)) };
    }
    if (eql(u8, tool, "agent_message.send")) return .{ .ok = try family.send(c.s, c.args) };
    if (eql(u8, tool, "rlm.list_subagents")) return .{ .ok = try family.list(c.s) };
    if (eql(u8, tool, "rlm.delete_subagent")) return .{ .ok = try schedulerFor(c.s.rt).deleteSubagent(c.s, try c.need("target")) };
    if (eql(u8, tool, "rlm.agents")) return .{ .ok = try schedulerFor(c.s.rt).agents(c.s, c.flag("include_external") orelse false, c.flag("include_status") orelse false) };
    if (eql(u8, tool, "rlm.send")) {
        const lane = std.meta.stringToEnum(@import("../agent/rlm/inbox.zig").Lane, c.str("delivery_mode") orelse "steer") orelse return error.InvalidDeliveryMode;
        return .{ .ok = try schedulerFor(c.s.rt).send(c.s, try c.need("target"), try c.need("message"), lane) };
    }
    const inbox = @import("../agent/rlm/inbox.zig");
    if (eql(u8, tool, "rlm.inbox")) return .{ .ok = try inbox.call(c.s, c.token, .legacy, c.args) };
    if (eql(u8, tool, "rlm.inbox.count")) return .{ .ok = try inbox.call(c.s, c.token, .count, c.args) };
    if (eql(u8, tool, "rlm.inbox.read")) return .{ .ok = try inbox.call(c.s, c.token, .read, c.args) };
    if (std.mem.startsWith(u8, tool, "rlm.board.")) {
        const board = @import("../agent/rlm/board.zig");
        return .{ .ok = try board.call(c.s, c.token, tool["rlm.board.".len..], c.args) };
    }
    if (eql(u8, tool, "rlm.collect")) return rlmCollect(c);
    if (eql(u8, tool, "rlm.messages")) return rlmMessages(c);
    if (eql(u8, tool, "rlm.gather")) return rlmGather(c);
    if (eql(u8, tool, "rlm.spawn")) return rlmSpawn(c);
    if (eql(u8, tool, "rlm.wait")) return .{ .ok = try schedulerFor(c.s.rt).wait(c.s, try c.need("id"), c.token) };
    if (eql(u8, tool, "skills.list")) return skillsList(c);
    if (eql(u8, tool, "skills.invoke")) return skillsInvoke(c);
    if (eql(u8, tool, "mcp.servers")) return .{ .ok = try c.s.mcp.serversJson(c.a) };
    const discovery = @import("../mcp/discovery.zig");
    if (discovery.handles(tool)) return .{ .ok = try discovery.run(&c.s.mcp, c.a, c.token, tool, c.args) };
    if (eql(u8, tool, "mcp.tools")) return mcpTools(c);
    if (eql(u8, tool, "mcp.describe")) return mcpDescribe(c);
    if (eql(u8, tool, "mcp.search")) return .{ .ok = try c.s.mcp.searchJson(c.a, c.str("query") orelse "") };
    if (eql(u8, tool, "mcp.call")) return mcpCall(c);
    if (eql(u8, tool, "harness.snapshot") or eql(u8, tool, "harness.edit")) {
        const registry = @import("harness_state.zig");
        var arena = std.heap.ArenaAllocator.init(c.a);
        defer arena.deinit();
        const a = arena.allocator();
        const args: std.json.Value = .{ .object = c.args };
        const store = try registry.select(a, c.s, args);
        if (eql(u8, tool, "harness.snapshot")) return .{ .ok = try registry.snapshot(c.a, store, c.s) };
        const mutation = registry.Mutation.prepare(store, args) catch |err| {
            if (err == error.EntryNotFound and eql(u8, c.str("action") orelse "", "delete")) return .{ .ok = try c.a.dupe(u8, "false") };
            return err;
        };
        var rp = try c.resolve(store.path);
        defer rp.deinit(c.a);
        if (try c.gate(.{
            .effect = .write,
            .inside = rp.inside,
            .protected = rp.protected_git,
            .kind = tool,
            .path = c.approvalPath(&rp),
            .escalate = c.escapesSandbox(&rp),
            .diff = try mutation.diff(a),
        })) |msg| return .{ .err = msg };
        return .{ .ok = try mutation.apply(c.a, c.s, store) };
    }
    if (eql(u8, tool, "harness.instructions_for")) {
        const instructions = try c.s.harness().instructionsFor(try c.need("directory"));
        defer c.a.free(instructions);
        return .{ .ok = try c.jsonString(instructions) };
    }
    if (eql(u8, tool, "harness.read_memory")) {
        const mem = try c.s.workspace.harness.readMemory();
        defer c.a.free(mem);
        return .{ .ok = try c.jsonString(mem) };
    }
    if (eql(u8, tool, "user.ask")) return .{ .ok = try c.s.askUser(c.token, c.args) };
    if (eql(u8, tool, "harness.search_memories")) {
        return .{ .ok = try @import("../extensibility/harness/memory.zig").searchJson(c.s, try c.need("query"), try integerArg(c, "limit", 5)) };
    }
    if (eql(u8, tool, "harness.search_history")) {
        return .{ .ok = try c.s.searchHistoryJson(try c.need("query"), try optionalStringArg(c, "role"), try integerArg(c, "limit", 10)) };
    }
    return fail(c, "Unknown host tool: {s}", .{tool});
}

// ------------------------------------------------------------------- fs

fn gateRead(c: Ctx, kind: []const u8, rp: *const policy.ResolvedPath) !?Outcome {
    const sandboxed = c.s.rt.sandboxProfile(c.s.policy().getMode()) != .none;
    const skill_root = if (!rp.inside) c.s.harness().isInsideSkillDir(rp.real) else false;
    if (try c.gate(.{ .effect = .read, .inside = rp.inside, .skill_root = skill_root, .kind = kind, .path = c.approvalPath(rp), .sandboxed = sandboxed })) |msg| return .{ .err = msg };
    return null;
}

fn fsRead(c: Ctx) !Outcome {
    var rp = try c.resolve(try c.need("path"));
    defer rp.deinit(c.a);
    if (try gateRead(c, "fs.read", &rp)) |o| return o;
    const start = c.int("start_line");
    const end = c.int("end_line");
    if (start != null or end != null) {
        const first = @max(start orelse 1, 1);
        const last = end orelse std.math.maxInt(i64);
        var file = try std.Io.Dir.cwd().openFile(c.io, rp.full, .{});
        defer file.close(c.io);
        var buf: [16 * 1024]u8 = undefined;
        var reader = file.reader(c.io, &buf);
        var line: i64 = 1;
        while (line < first) : (line += 1) {
            _ = reader.interface.discardDelimiterInclusive('\n') catch |err| switch (err) {
                error.EndOfStream => return .{ .ok = try c.jsonString("") },
                else => return err,
            };
        }
        var out: std.Io.Writer.Allocating = .init(c.a);
        defer out.deinit();
        while (line <= last) {
            const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            const newline = std.mem.indexOfScalar(u8, chunk, '\n');
            const count = if (newline) |at| at + 1 else chunk.len;
            if (count > MAX_READ_BYTES - out.written().len)
                return fail(c, "Selected lines exceed {d} bytes; read fewer lines", .{MAX_READ_BYTES});
            try out.writer.writeAll(chunk[0..count]);
            reader.interface.toss(count);
            if (newline != null) line += 1;
        }
        return .{ .ok = try c.jsonString(out.written()) };
    }
    const content = std.Io.Dir.cwd().readFileAlloc(c.io, rp.full, c.a, .limited(MAX_READ_BYTES)) catch |err| switch (err) {
        error.StreamTooLong => return fail(c, "{s} is larger than {d} bytes; read a line range or use sh.run", .{ c.displayPath(rp.full), MAX_READ_BYTES }),
        else => return fail(c, "fs.read {s}: {s}", .{ c.displayPath(rp.full), @errorName(err) }),
    };
    defer c.a.free(content);

    return .{ .ok = try c.jsonString(content) };
}

fn fsList(c: Ctx) !Outcome {
    var rp = try c.resolve(c.str("path") orelse ".");
    defer rp.deinit(c.a);
    if (try gateRead(c, "fs.list", &rp)) |o| return o;
    var dir = std.Io.Dir.cwd().openDir(c.io, rp.full, .{ .iterate = true }) catch |err|
        return fail(c, "fs.list {s}: {s}", .{ c.displayPath(rp.full), @errorName(err) });
    defer dir.close(c.io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| c.a.free(n);
        names.deinit(c.a);
    }
    var it = dir.iterate();
    while (try it.next(c.io)) |entry| {
        const suffix: []const u8 = if (entry.kind == .directory) "/" else "";
        try names.append(c.a, try std.fmt.allocPrint(c.a, "{s}{s}", .{ entry.name, suffix }));
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return .{ .ok = try jsonStringArray(c.a, names.items) };
}

fn fsExists(c: Ctx) !Outcome {
    var rp = try c.resolve(try c.need("path"));
    defer rp.deinit(c.a);
    if (try gateRead(c, "fs.exists", &rp)) |o| return o;
    const exists = if (std.Io.Dir.cwd().statFile(c.io, rp.full, .{})) |_| true else |_| false;
    return .{ .ok = try c.a.dupe(u8, if (exists) "true" else "false") };
}

fn readExisting(c: Ctx, full: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(c.io, full, c.a, .limited(MAX_EDIT_FILE_BYTES)) catch |err| switch (err) {
        error.FileNotFound => null,
        error.StreamTooLong => error.FileTooLarge,
        else => err,
    };
}

fn existingReadError(c: Ctx, full: []const u8, err: anyerror) anyerror!Outcome {
    if (err == error.FileTooLarge)
        return fail(c, "{s} is larger than {d} bytes; use sh.run to rewrite it", .{ c.displayPath(full), MAX_EDIT_FILE_BYTES });
    return err;
}

fn permissionsOf(c: Ctx, full: []const u8) std.Io.File.Permissions {
    const st = std.Io.Dir.cwd().statFile(c.io, full, .{}) catch return .default_file;
    return st.permissions;
}

fn recordWorkspaceWrite(c: Ctx, path: *const policy.ResolvedPath, before: ?[]const u8, after: []const u8) void {
    if (!path.inside) return;
    const shadow = @import("../session/shadow_git.zig");
    @import("../session/rewind.zig").recordWrite(c.s, c.displayPath(path.full), if (before) |b| shadow.blobId(b) else shadow.absent, shadow.blobId(after));
}

fn writeFile(c: Ctx, kind: []const u8) !Outcome {
    const content = try c.need("content");
    const rel = try c.need("path");
    var rp = try c.resolve(rel);
    defer rp.deinit(c.a);
    if (!schedulerFor(c.s.rt).allowsWrite(c.s, &rp)) return fail(c, "Outside delegated owned_paths: {s}", .{c.displayPath(rp.full)});
    const current = readExisting(c, rp.full) catch |err| return existingReadError(c, rp.full, err);
    defer if (current) |cur| c.a.free(cur);

    const create = std.mem.eql(u8, kind, "edit.create");
    if (create and current != null) return fail(c, "{s} already exists; read it before editing", .{c.displayPath(rp.full)});
    const shown = c.approvalPath(&rp);
    const d = try diff.unifiedDiff(c.a, shown, current orelse "", content);
    defer c.a.free(d);
    if (try c.gate(.{
        .effect = .write,
        .inside = rp.inside,
        .protected = rp.protected_git,
        .kind = kind,
        .path = shown,
        .diff = d,
        .escalate = c.escapesSandbox(&rp),
    })) |msg| return .{ .err = msg };
    var target: policy.ResolvedPath = undefined;
    if (try c.recheckTarget(rel, &rp, kind, &target)) |msg| return .{ .err = msg };
    defer target.deinit(c.a);
    if (try changedSince(c, target.real, current)) return fail(c, "{s} changed while awaiting approval; re-read it and retry", .{c.displayPath(rp.full)});

    if (create) {
        atomicCreateFile(c.a, c.io, target.real, content, .default_file) catch |err| switch (err) {
            error.PathAlreadyExists => return fail(c, "{s} already exists; read it before editing", .{c.displayPath(rp.full)}),
            else => return err,
        };
    } else try atomicWriteFile(c.a, c.io, target.real, content, permissionsOf(c, target.real));
    recordWorkspaceWrite(c, &rp, current, content);
    return .{ .ok = try std.fmt.allocPrint(c.a, "{{\"ok\":true,\"bytes\":{d},\"created\":{s}}}", .{ content.len, if (current == null) "true" else "false" }) };
}

/// True if the file no longer matches what the approval diff was built from.
fn changedSince(c: Ctx, full: []const u8, before: ?[]const u8) !bool {
    const now = readExisting(c, full) catch |err| {
        if (err == error.FileTooLarge) return true;
        return err;
    };
    defer if (now) |n| c.a.free(n);
    if (before == null and now == null) return false;
    if (before == null or now == null) return true;
    return !std.mem.eql(u8, before.?, now.?);
}

fn editReplace(c: Ctx) !Outcome {
    const old = try c.need("old");
    const new = try c.need("new");
    const replace_all = c.flag("replace_all") orelse false;
    if (old.len == 0) return fail(c, "edit.replace: `old` must not be empty", .{});
    const rel = try c.need("path");
    var rp = try c.resolve(rel);
    defer rp.deinit(c.a);
    if (!schedulerFor(c.s.rt).allowsWrite(c.s, &rp)) return fail(c, "Outside delegated owned_paths: {s}", .{c.displayPath(rp.full)});
    const display = c.displayPath(rp.full);

    const current = (readExisting(c, rp.full) catch |err| return existingReadError(c, rp.full, err)) orelse return fail(c, "edit.replace: {s} does not exist", .{display});
    defer c.a.free(current);
    const count = std.mem.count(u8, current, old);
    if (count == 0) return fail(c, "edit.replace: `old` text not found in {s}", .{display});
    if (count > 1 and !replace_all) return fail(c, "edit.replace: `old` matches {d} times in {s}; include more context or pass replace_all=True", .{ count, display });

    const updated = if (replace_all)
        try std.mem.replaceOwned(u8, c.a, current, old, new)
    else blk: {
        const idx = std.mem.indexOf(u8, current, old).?;
        break :blk try std.mem.concat(c.a, u8, &.{ current[0..idx], new, current[idx + old.len ..] });
    };
    defer c.a.free(updated);

    const shown = c.approvalPath(&rp);
    const d = try diff.unifiedDiff(c.a, shown, current, updated);
    defer c.a.free(d);
    if (try c.gate(.{
        .effect = .write,
        .inside = rp.inside,
        .protected = rp.protected_git,
        .kind = "edit.replace",
        .path = shown,
        .diff = d,
        .escalate = c.escapesSandbox(&rp),
    })) |msg| return .{ .err = msg };
    var target: policy.ResolvedPath = undefined;
    if (try c.recheckTarget(rel, &rp, "edit.replace", &target)) |msg| return .{ .err = msg };
    defer target.deinit(c.a);
    if (try changedSince(c, target.real, current)) return fail(c, "{s} changed while awaiting approval; re-read it and retry", .{display});

    try atomicWriteFile(c.a, c.io, target.real, updated, permissionsOf(c, target.real));
    recordWorkspaceWrite(c, &rp, current, updated);
    return .{ .ok = try std.fmt.allocPrint(c.a, "{{\"ok\":true,\"replaced\":{d}}}", .{if (replace_all) count else 1}) };
}

// --------------------------------------------------------------- search

fn searchGlob(c: Ctx) !Outcome {
    // Strip leading "./" prefixes only; trimStart would also eat the dot of
    // hidden paths such as ".github/**".
    var pattern = c.str("pattern") orelse "*";
    while (std.mem.startsWith(u8, pattern, "./")) pattern = pattern[2..];
    var root = try std.Io.Dir.cwd().openDir(c.io, c.workspace(), .{ .iterate = true });
    defer root.close(c.io);
    var walker = try root.walkSelectively(c.a);
    defer walker.deinit();

    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |p| c.a.free(p);
        out.deinit(c.a);
    }
    while (try walker.next(c.io)) |entry| {
        if (c.token.isCancelled()) return error.Interrupted;
        if (entry.kind == .directory) {
            if (isSkippedDir(entry.basename) and !std.mem.startsWith(u8, pattern, entry.path)) continue;
            walker.enter(c.io, entry) catch continue;
        }
        if (globMatch(pattern, entry.path)) {
            try out.append(c.a, try c.a.dupe(u8, entry.path));
            if (out.items.len >= MAX_GLOB_RESULTS) break;
        }
    }
    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, x: []u8, y: []u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return .{ .ok = try jsonStringArray(c.a, out.items) };
}

fn isSkippedDir(name: []const u8) bool {
    const skipped = [_][]const u8{ ".git", "node_modules", ".zig-cache", "zig-out", "__pycache__", ".venv" };
    for (skipped) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

pub const globMatch = @import("../../core/path_glob.zig").globMatch;

fn relativeToWorkspace(ws_path: []const u8, full: []const u8) []const u8 {
    const ws = std.mem.trimEnd(u8, ws_path, "/");
    if (std.mem.startsWith(u8, full, ws) and full.len > ws.len and full[ws.len] == '/') return full[ws.len + 1 ..];
    return full;
}

fn formatSearchMatches(
    a: Allocator,
    stdout: []const u8,
    stdout_truncated: bool,
    search_root: []const u8,
    ws_path: []const u8,
    is_dir: bool,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    var it = std.mem.splitScalar(u8, stdout, '\n');
    var n: usize = 0;
    var truncated = stdout_truncated;
    var cur_file: []const u8 = "";
    var cur_file_count: usize = 0;
    while (it.next()) |line| {
        const tr = std.mem.trimEnd(u8, line, "\r");
        if (tr.len == 0) continue;
        const file_key: []const u8 = if (is_dir) blk: {
            const colon = std.mem.indexOfScalar(u8, tr, ':') orelse break :blk tr;
            break :blk tr[0..colon];
        } else "";
        if (!std.mem.eql(u8, cur_file, file_key)) {
            cur_file = file_key;
            cur_file_count = 0;
        }
        cur_file_count += 1;
        if (cur_file_count > MAX_SEARCH_PER_FILE) {
            truncated = true;
            continue;
        }
        if (n >= MAX_SEARCH_MATCHES) {
            truncated = true;
            break;
        }
        if (n > 0) try aw.writer.writeByte(',');
        n += 1;
        try aw.writer.writeAll("{\"match\":");
        const shown = if (std.mem.startsWith(u8, tr, search_root)) relativeToWorkspace(ws_path, tr) else tr;
        try frames.writeJsonString(&aw.writer, shown[0..@min(shown.len, 2000)]);
        try aw.writer.writeByte('}');
    }
    if (truncated) {
        if (n > 0) try aw.writer.writeByte(',');
        try aw.writer.print("{{\"truncated\":true,\"shown\":{d},\"max_matches\":{d},\"per_file_limit\":{d}}}", .{
            n,
            MAX_SEARCH_MATCHES,
            MAX_SEARCH_PER_FILE,
        });
    }
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

fn searchRg(c: Ctx) !Outcome {
    const query = try c.need("query");
    var rp = try c.resolve(c.str("path") orelse ".");
    defer rp.deinit(c.a);
    if (try gateRead(c, "search.rg", &rp)) |o| return o;

    const is_dir = if (std.Io.Dir.cwd().statFile(c.io, rp.full, .{})) |st| st.kind == .directory else |_| true;
    // `-m 51` lets us distinguish "exactly 50 matches" from "capped at 50 per file".
    const rg_argv = [_][]const u8{ "rg", "-n", "--no-heading", "--color=never", "-m", "51", "-e", query, "--", rp.full };
    const grep_argv = [_][]const u8{ "grep", "-rnI", "-m", "51", "-e", query, "--", rp.full };
    var res = shell.run(c.a, c.io, .{ .argv = &rg_argv, .cwd = c.workspace(), .timeout_ms = 30_000, .token = c.token }) catch |err| switch (err) {
        error.FileNotFound => try shell.run(c.a, c.io, .{ .argv = &grep_argv, .cwd = c.workspace(), .timeout_ms = 30_000, .token = c.token }),
        else => return err,
    };
    defer res.deinit(c.a);
    if (res.cancelled) return error.Interrupted;
    // Exit code 1 means "no matches" for both tools.
    if (res.exit_code > 1) return fail(c, "search.rg: {s}", .{std.mem.trim(u8, res.stderr, " \r\n")});

    return .{ .ok = try formatSearchMatches(c.a, res.stdout, res.truncated, rp.full, c.workspace(), is_dir) };
}

// ---------------------------------------------------------------- shell

fn resolveCwd(c: Ctx) !policy.ResolvedPath {
    return c.resolve(c.str("cwd") orelse ".");
}

/// A shell command after the policy gate: the argv to spawn (inside the
/// sandbox unless escalated) and its resolved cwd.
const ShellPlan = struct {
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8,
    cwd: policy.ResolvedPath,

    fn deinit(self: *ShellPlan, a: Allocator) void {
        self.cwd.deinit(a);
        self.arena.deinit();
    }
};

/// Gates `cmd` and builds its argv. In sandboxed modes commands run inside
/// the kernel's sandbox without asking; `escalate=True` asks to run outside it.
/// Returns an owned rejection message in `rejected`.
fn planShell(c: Ctx, kind: []const u8, cmd: []const u8, rejected: *?[]u8) !?ShellPlan {
    var cwd = try resolveCwd(c);
    errdefer cwd.deinit(c.a);
    const escalate = c.flag("escalate") orelse false;
    const rt = c.s.rt;
    // Read the mode once so the gate and the argv agree.
    const mode_profile = rt.sandboxProfile(c.s.policy().getMode());
    const profile = if (escalate) .none else mode_profile;
    // The sandbox's writable root is the session workspace, never the
    // model's cwd; a cwd outside it still asks and runs outside the sandbox.
    const sandboxed = profile != .none and cwd.inside;
    if (try c.gate(.{
        .effect = .exec,
        .inside = cwd.inside,
        .kind = kind,
        .path = c.approvalPath(&cwd),
        .cwd = cwd.real,
        .command = cmd,
        .sandboxed = sandboxed,
        .escalate = !sandboxed and mode_profile != .none,
        .justification = c.str("justification") orelse "",
    })) |msg| {
        cwd.deinit(c.a);
        rejected.* = msg;
        return null;
    }
    var arena: std.heap.ArenaAllocator = .init(c.a);
    errdefer arena.deinit();
    const inner: []const []const u8 = &.{ "/bin/sh", "-c", cmd };
    const argv = if (sandboxed)
        try sandbox.wrap(arena.allocator(), c.io, rt.sandbox, .{ .profile = profile, .workspace = c.workspace() }, inner)
    else
        try arena.allocator().dupe([]const u8, inner);
    return .{ .arena = arena, .argv = argv, .cwd = cwd };
}

/// A PTY is opened in the persistent kernel. Do not authorize a different
/// command than the one that kernel will start or allow a sandbox escape.
fn authorizeTerminal(c: Ctx) !Outcome {
    if (c.requested != null) return fail(c, "sh.start cannot run a command rewritten by a hook", .{});
    if (c.flag("escalate") orelse false) return fail(c, "Interactive terminals cannot escalate", .{});
    var cwd = try resolveCwd(c);
    defer cwd.deinit(c.a);
    if (!cwd.inside) return fail(c, "Terminal cwd must be inside the workspace", .{});
    if (try c.gate(.{
        .effect = .exec,
        .kind = "sh.start",
        .inside = true,
        .path = c.approvalPath(&cwd),
        .cwd = cwd.real,
        .command = try c.need("cmd"),
        .sandboxed = c.s.rt.sandboxProfile(c.s.policy().getMode()) != .none,
    })) |msg| return .{ .err = msg };
    return .{ .ok = try c.a.dupe(u8, "true") };
}

fn shRun(c: Ctx) !Outcome {
    const cmd = try c.need("cmd");
    var rejected: ?[]u8 = null;
    var plan = (try planShell(c, "sh.run", cmd, &rejected)) orelse return .{ .err = rejected.? };
    defer plan.deinit(c.a);

    const timeout_s: u64 = @intCast(std.math.clamp(c.int("timeout") orelse 120, 1, 1800));
    var res = try shell.run(c.a, c.io, .{
        .argv = plan.argv,
        .cwd = plan.cwd.full,
        .timeout_ms = timeout_s * 1000,
        .token = c.token,
    });
    defer res.deinit(c.a);
    if (res.cancelled) return error.Interrupted;

    var o = try frames.JsonObject.init(c.a);
    defer o.deinit();
    try o.int("exit_code", res.exit_code);
    try o.str("stdout", res.stdout);
    try o.str("stderr", res.stderr);
    try o.boolean("timed_out", res.timed_out);
    try o.boolean("truncated", res.truncated);
    return .{ .ok = try o.finish() };
}

fn shBg(c: Ctx) !Outcome {
    const cmd = try c.need("cmd");
    var rejected: ?[]u8 = null;
    var plan = (try planShell(c, "sh.bg", cmd, &rejected)) orelse return .{ .err = rejected.? };
    defer plan.deinit(c.a);
    return .{ .ok = try schedulerFor(c.s.rt).spawnShell(c.s, cmd, plan.argv, plan.cwd.full, c.str("name")) };
}

// ------------------------------------------------------------------ rlm

fn integerArg(c: Ctx, key: []const u8, default: i64) !i64 {
    const value = c.args.get(key) orelse return default;
    if (value != .integer) return error.ExpectedInteger;
    return value.integer;
}

fn optionalStringArg(c: Ctx, key: []const u8) !?[]const u8 {
    const value = c.args.get(key) orelse return null;
    return switch (value) {
        .null => null,
        .string => |s| s,
        else => error.ExpectedString,
    };
}

fn rlmCollect(c: Ctx) !Outcome {
    const ids = c.args.get("task_ids") orelse .null;
    const targets = switch (ids) {
        .null => null,
        .array => |array| array.items,
        else => return error.ExpectedTaskList,
    };
    const timeout = try integerArg(c, "timeout_ms", 0);
    if (timeout < 0) return error.InvalidTimeout;
    const wait_any = c.args.get("wait_any") orelse std.json.Value{ .bool = false };
    if (wait_any != .bool) return error.ExpectedBoolean;
    return .{ .ok = try schedulerFor(c.s.rt).collect(c.s, targets, timeout, wait_any.bool, c.token) };
}

fn rlmMessages(c: Ctx) !Outcome {
    const target = if (try optionalStringArg(c, "task_id")) |id|
        try schedulerFor(c.s.rt).childSession(c.s, id)
    else
        c.s;
    return .{ .ok = try target.messagesJson(try optionalStringArg(c, "role"), try integerArg(c, "start", -10), try integerArg(c, "limit", 10)) };
}

fn rlmAllowed(c: Ctx) ?Outcome {
    if (c.s.depth >= c.s.maxDepth()) return fail(c, "rlm: maximum subagent depth ({d}) reached", .{c.s.maxDepth()});
    return null;
}

fn rlmGather(c: Ctx) !Outcome {
    if (rlmAllowed(c)) |o| return o;
    const tasks = c.args.get("tasks") orelse return error.MissingArgument;
    if (tasks != .array) return fail(c, "rlm.gather: `tasks` must be a list", .{});
    const out = schedulerFor(c.s.rt).gather(c.s, tasks.array.items, c.token) catch |err| switch (err) {
        error.UnknownSubagent => return fail(c, "rlm.gather: unknown subagent definition", .{}),
        else => return err,
    };
    return .{ .ok = out };
}

fn rlmSpawn(c: Ctx) !Outcome {
    if (rlmAllowed(c)) |o| return o;
    const task = try c.need("task");
    const background = c.flag("background") orelse true;
    const agent_opt = c.str("agent");
    const explicit_model = c.str("model");
    var agents: ?@import("../extensibility/harness/agents.zig").DiscoveryResult = null;
    defer if (agents) |*d| d.deinit(c.a);
    const id = schedulerFor(c.s.rt).spawnNamed(c.s, task, c.str("name"), background, c.args.get("factory_context"), agent_opt, explicit_model, &agents, c.args) catch |err| switch (err) {
        error.UnknownSubagent => return fail(c, "Unknown subagent definition: '{s}'", .{agent_opt.?}),
        else => return err,
    };
    defer c.a.free(id);
    if (!background) return .{ .ok = try schedulerFor(c.s.rt).wait(c.s, id, c.token) };
    return .{ .ok = try schedulerFor(c.s.rt).statusJson(c.s, id) };
}

// --------------------------------------------------------- skills & mcp

fn freeRules(a: Allocator, rules: []skills_mod.VisibilityRule) void {
    for (rules) |*r| {
        var rr = r.*;
        rr.deinit(a);
    }
    a.free(rules);
}

fn skillsList(c: Ctx) !Outcome {
    const rules = try c.s.copySkillVisibility(c.a);
    defer freeRules(c.a, rules);
    var disc = try c.s.harness().discoverSkills(rules);
    defer disc.deinit(c.a);

    var aw: std.Io.Writer.Allocating = .init(c.a);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    var first = true;
    for (disc.skills.items) |sk| {
        if (!sk.valid or sk.shadowed_by != null or !sk.visibility.modelVisible()) continue;
        if (!first) try aw.writer.writeByte(',');
        first = false;
        var o = try frames.JsonObject.init(c.a);
        defer o.deinit();
        try o.str("name", sk.name);
        try o.str("description", sk.description);
        try o.str("source", sk.source.toString());
        try o.optStr("entrypoint", sk.entrypoint);
        const obj = try o.finish();
        defer c.a.free(obj);
        try aw.writer.writeAll(obj);
    }
    try aw.writer.writeByte(']');
    return .{ .ok = try aw.toOwnedSlice() };
}

fn skillsInvoke(c: Ctx) !Outcome {
    const name = try c.need("name");
    const raw_args = c.str("args") orelse "";

    const rules = try c.s.copySkillVisibility(c.a);
    defer freeRules(c.a, rules);
    var disc = try c.s.harness().discoverSkills(rules);
    defer disc.deinit(c.a);

    const sk = disc.findActive(name) orelse return fail(c, "Skill '{s}' not found", .{name});
    if (!sk.valid) {
        return fail(c, "Skill '{s}' is invalid: {s}", .{ name, sk.error_msg orelse "parse error" });
    }
    if (!sk.visibility.modelVisible()) {
        return fail(c, "Skill '{s}' is not available to the model (visibility: {s})", .{ name, sk.visibility.toString() });
    }

    const rendered = try skills_mod.render(c.a, sk.kind, sk.body, raw_args, sk.dir, c.s.id);
    defer c.a.free(rendered);

    if (sk.context == .fork) {
        if (c.s.depth >= c.s.maxDepth()) {
            return fail(c, "Cannot fork skill '{s}' at maximum subagent depth ({d}); execute it inline instead", .{ name, c.s.maxDepth() });
        }
        const fork_json = schedulerFor(c.s.rt).spawnSkillFork(c.s, sk.name, sk.dir, rendered, c.token) catch |err| switch (err) {
            error.Interrupted => return error.Interrupted,
            else => return fail(c, "skills.invoke fork '{s}' failed: {s}", .{ name, @errorName(err) }),
        };
        return .{ .ok = fork_json };
    }

    if (c.s.hasLoadedSkill(sk.name, rendered)) {
        var o = try frames.JsonObject.init(c.a);
        defer o.deinit();
        try o.str("name", sk.name);
        try o.str("dir", sk.dir);
        try o.boolean("injected", false);
        try o.str("reason", "already loaded");
        return .{ .ok = try o.finish() };
    }

    const wrapped = try std.fmt.allocPrint(c.a, "<skill name=\"{s}\" source=\"{s}\" dir=\"{s}\">\n{s}\n</skill>", .{
        sk.name,
        sk.source.toString(),
        sk.dir,
        rendered,
    });
    defer c.a.free(wrapped);
    try c.s.queueSkillInjection(sk.name, sk.source.toString(), wrapped, rendered);

    var o = try frames.JsonObject.init(c.a);
    defer o.deinit();
    try o.str("name", sk.name);
    try o.str("dir", sk.dir);
    try o.boolean("injected", true);
    return .{ .ok = try o.finish() };
}

fn mcpTools(c: Ctx) !Outcome {
    const server = try c.need("server");
    const registry = c.s.mcp.forServer(server);
    const json = registry.toolsJson(c.a, server) catch |err| switch (err) {
        error.UnknownServer => return fail(c, "Unknown MCP server '{s}'", .{server}),
        error.ServerNotReady => {
            const err_s = try registry.lastErrorDup(server);
            defer c.a.free(err_s);
            return fail(c, "MCP server '{s}' is not ready: {s}", .{ server, err_s });
        },
        else => return err,
    };
    return .{ .ok = json };
}

fn mcpDescribe(c: Ctx) !Outcome {
    const server = try c.need("server");
    const tool = try c.need("tool");
    const registry = c.s.mcp.forServer(server);
    const json = registry.describeJson(c.a, server, tool) catch |err| switch (err) {
        error.UnknownServer => return fail(c, "Unknown MCP server '{s}'", .{server}),
        error.ServerNotReady => {
            const err_s = try registry.lastErrorDup(server);
            defer c.a.free(err_s);
            return fail(c, "MCP server '{s}' is not ready: {s}", .{ server, err_s });
        },
        error.ToolDisabled => return fail(c, "MCP tool '{s}.{s}' is disabled", .{ server, tool }),
        error.UnknownTool => return fail(c, "Unknown MCP tool '{s}.{s}'", .{ server, tool }),
        else => return err,
    };
    return .{ .ok = json };
}

fn mcpCall(c: Ctx) !Outcome {
    const server = try c.need("server");
    const tool = try c.need("tool");

    const args_val = c.args.get("arguments");
    const min_args = if (args_val) |v| blk: {
        if (v == .null) break :blk try c.a.dupe(u8, "{}");
        break :blk try frames.stringifyValue(c.a, v);
    } else try c.a.dupe(u8, "{}");
    defer c.a.free(min_args);

    const pretty_args = if (args_val) |v| blk: {
        if (v == .null) break :blk try c.a.dupe(u8, "{}");
        break :blk try std.json.Stringify.valueAlloc(c.a, v, .{ .whitespace = .indent_2 });
    } else try c.a.dupe(u8, "{}");
    defer c.a.free(pretty_args);

    const registry = c.s.mcp.forServer(server);
    var meta = registry.prepareCall(server, tool, c.token) catch |err| switch (err) {
        error.Interrupted => return error.Interrupted,
        error.UnknownServer => return fail(c, "Unknown MCP server '{s}'", .{server}),
        error.ServerDisabled => return fail(c, "MCP server '{s}' is disabled", .{server}),
        error.ServerUntrusted => return fail(c, "MCP server '{s}' is untrusted (awaiting user approval in /mcp)", .{server}),
        error.ToolDisabled => return fail(c, "MCP tool '{s}.{s}' is disabled", .{ server, tool }),
        error.UnknownTool => return fail(c, "Unknown MCP tool '{s}.{s}'", .{ server, tool }),
        error.ServerFailed => {
            const err_s = try registry.lastErrorDup(server);
            defer c.a.free(err_s);
            return fail(c, "MCP server '{s}' failed: {s}", .{ server, err_s });
        },
        else => return err,
    };
    defer meta.deinit(c.a);

    const display_cmd = try std.fmt.allocPrint(c.a, "{s}.{s}({s})", .{ meta.server, meta.tool, pretty_args });
    defer c.a.free(display_cmd);

    if (try c.gate(.{
        .effect = .mcp,
        .inside = true,
        .read_only = meta.read_only,
        .always_allowed = meta.always_allowed,
        .mcp_server = meta.server,
        .mcp_tool = meta.tool,
        .mcp_description = meta.description,
        .kind = "mcp.call",
        .command = display_cmd,
    })) |msg| return .{ .err = msg };

    const call_id = try std.fmt.allocPrint(c.a, "mcp-{x}-{d}", .{ @as(u64, @intCast(@max(c.s.rt.nowMs(), 0))), c.s.takeShellExecId() });
    defer c.a.free(call_id);
    var event = wire.McpCall{ .id = call_id, .exec_id = c.exec_id, .server = meta.server, .tool = meta.tool, .args_summary = @import("../session/journal.zig").utf8Prefix(min_args, 240), .read_only = meta.read_only };
    const requested = if (c.requested) |original| blk: {
        const args = try frames.stringifyValue(c.a, original.get("arguments") orelse .null);
        defer c.a.free(args);
        break :blk try c.a.print("{s}.{s}({s})", .{
            frames.getStringField(original, "server") orelse "",
            frames.getStringField(original, "tool") orelse "",
            @import("../session/journal.zig").utf8Prefix(args, 240),
        });
    } else null;
    defer if (requested) |text| c.a.free(text);
    event.requested_summary = requested;
    const name = try c.a.print("{s}.{s}", .{ meta.server, meta.tool });
    defer c.a.free(name);
    const span = spans.Span.begin(c.s, .MCP, c.host_span_id, name, call_id);
    var status: spans.Status = .failed;
    defer span.finish(if (c.token.isCancelled()) .interrupted else status);
    try emitMcp(c, .@"mcp.call_start", event);

    const start = std.Io.Clock.awake.now(c.io);
    var mapped = registry.callTool(&meta, min_args, c.s.root().artifact_dir, c.token) catch |err| blk: {
        const msg = try std.fmt.allocPrint(c.a, "MCP call failed: {s}", .{@errorName(err)});
        break :blk @import("../mcp/registry.zig").MappedResult{ .mcp_err = msg };
    };
    defer mapped.deinit(c.a);
    const duration_ms: i64 = @max(start.durationTo(std.Io.Clock.awake.now(c.io)).toMilliseconds(), 0);

    status = if (mapped == .ok) .completed else .failed;
    event.ok = mapped == .ok;
    event.duration_ms = duration_ms;
    event.@"error" = if (mapped == .mcp_err) mapped.mcp_err else "";
    event.ts_ms = c.s.rt.nowMs();
    try emitMcp(c, .@"mcp.call_end", event);

    return switch (mapped) {
        .ok => |json| .{ .ok = try c.a.dupe(u8, json) },
        .mcp_err => |msg| .{ .mcp_err = try c.a.dupe(u8, msg) },
    };
}

fn jsonStringArray(a: Allocator, items: []const []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    for (items, 0..) |it, idx| {
        if (idx > 0) try aw.writer.writeByte(',');
        try frames.writeJsonString(&aw.writer, it);
    }
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

test "globMatch semantics" {
    try std.testing.expect(globMatch("**/*.zig", "zig/ptc/tools.zig"));
    try std.testing.expect(globMatch("**/*.zig", "main.zig"));
    try std.testing.expect(globMatch("zig/*.zig", "zig/main.zig"));
    try std.testing.expect(!globMatch("zig/*.zig", "zig/ptc/tools.zig"));
    try std.testing.expect(globMatch("src/**", "src/a/b.ts"));
    try std.testing.expect(globMatch("?.txt", "a.txt"));
    try std.testing.expect(!globMatch("*.txt", "dir/a.txt"));
}

test "formatSearchMatches appends truncation sentinel when per-file or total caps are hit" {
    const a = std.testing.allocator;
    const exact = try formatSearchMatches(a, "/ws/a.txt:1:hi\n/ws/b.txt:2:hi\n", false, "/ws", "/ws", true);
    defer a.free(exact);
    try std.testing.expectEqualStrings("[{\"match\":\"a.txt:1:hi\"},{\"match\":\"b.txt:2:hi\"}]", exact);

    var per_file_in: std.Io.Writer.Allocating = .init(a);
    defer per_file_in.deinit();
    for (1..52) |idx| {
        try per_file_in.writer.print("/ws/many.txt:{d}:hit\n", .{idx});
    }
    const per_file_out = try formatSearchMatches(a, per_file_in.written(), false, "/ws", "/ws", true);
    defer a.free(per_file_out);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, per_file_out, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 51), parsed.value.array.items.len);
    const sentinel = parsed.value.array.items[50].object;
    try std.testing.expectEqual(true, frames.getBoolField(sentinel, "truncated").?);
    try std.testing.expectEqual(@as(i64, 50), frames.getIntField(sentinel, "shown").?);
}

fn emitMcp(c: Ctx, name: @import("../../core/protocol/wire.zig").Event, event: wire.McpCall) !void {
    const json = try frames.encodePayload(c.a, event);
    defer c.a.free(json);
    c.s.emitJson(name, json, true);
}
