const std = @import("std");
const ot = @import("opentui");
const api = ot.abi;
const Event = @import("view.zig").Event;
const Allocator = std.mem.Allocator;
const Sink = @typeInfo(@typeInfo(@TypeOf(ot.Context.sessionInputFeed)).@"fn".param_types[4].?).pointer.child;
const Record = std.meta.Elem(@FieldType(Sink, "events"));
extern "c" fn cfmakeraw(term: *std.posix.termios) void;
var quit_requested = std.atomic.Value(bool).init(false);
var suspend_requested = std.atomic.Value(bool).init(false);
fn terminalSignal(sig: std.posix.SIG) callconv(.c) void {
    if (sig == .TSTP) suspend_requested.store(true, .release) else quit_requested.store(true, .release);
}
const signals = [_]std.posix.SIG{ .INT, .TERM, .HUP, .TSTP };
fn size() !std.posix.winsize {
    var ws: std.posix.winsize = undefined;
    while (true) switch (std.c.errno(std.c.ioctl(1, @intCast(std.c.T.IOCGWINSZ), &ws))) {
        .SUCCESS => break,
        .INTR => continue,
        else => return error.TerminalSizeUnavailable,
    };
    if (ws.col == 0) ws.col = 80;
    if (ws.row == 0) ws.row = 24;
    return ws;
}
fn keyName(code: u32, raw: []const u8, name: *[1]u8) []const u8 {
    if (std.mem.eql(u8, raw, "\n")) return "linefeed";
    return switch (code) {
        api.OT_INPUT_KEY_ESCAPE => "escape",
        api.OT_INPUT_KEY_TAB => "tab",
        api.OT_INPUT_KEY_ENTER => "enter",
        api.OT_INPUT_KEY_KP_ENTER => "kpenter",
        api.OT_INPUT_KEY_BACKSPACE => "backspace",
        api.OT_INPUT_KEY_DELETE => "delete",
        api.OT_INPUT_KEY_LEFT => "left",
        api.OT_INPUT_KEY_RIGHT => "right",
        api.OT_INPUT_KEY_UP => "up",
        api.OT_INPUT_KEY_DOWN => "down",
        api.OT_INPUT_KEY_HOME => "home",
        api.OT_INPUT_KEY_END => "end",
        api.OT_INPUT_KEY_PAGE_UP => "pageup",
        api.OT_INPUT_KEY_PAGE_DOWN => "pagedown",
        api.OT_INPUT_KEY_F1...api.OT_INPUT_KEY_F1 + 34 => blk: {
            const names = comptime names: {
                @setEvalBranchQuota(30000);
                var keys: [35][]const u8 = undefined;
                for (&keys, 1..) |*key, i| key.* = std.fmt.comptimePrint("f{d}", .{i});
                break :names keys;
            };
            break :blk names[code - api.OT_INPUT_KEY_F1];
        },
        32...126 => blk: {
            name[0] = std.ascii.toLower(@intCast(code));
            break :blk name;
        },
        else => "",
    };
}
/// What Pylon tells the terminal it is doing through OSC 7501 (Program
/// Status Protocol). Terminal runtimes such as herdr-core read this instead
/// of guessing from screen text.
pub const ReportState = enum { idle, working, done, blocked, @"error" };
pub const ReportKind = enum { permission, question, auth };
pub const Report = struct {
    state: ReportState = .idle,
    /// Only meaningful while blocked.
    kind: ?ReportKind = null,
};

const States = std.enums.EnumSet(ReportState);

/// Derive the report from the TUI state. Pending user decisions win over the
/// turn lifecycle: an approval or question dialog means the agent is blocked
/// even while the engine still considers the turn busy.
pub fn report(s: *const @import("state/state.zig").State) Report {
    if (s.panels.question() != null) return .{ .state = .blocked, .kind = .question };
    if (s.panels.approval() != null or s.panels.trust() != null) return .{ .state = .blocked, .kind = .permission };
    return .{ .state = switch (s.terminal_status) {
        .idle => .idle,
        .working => .working,
        .done => .done,
        .@"error" => .@"error",
    } };
}

/// Pick the report to send: an advertised state, or idle when the terminal
/// does not accept ours. Kinds only travel with a blocked report.
fn effective(value: Report, accepted: States) ?Report {
    const state: ReportState = if (accepted.contains(value.state)) value.state else if (accepted.contains(.idle)) .idle else return null;
    return .{ .state = state, .kind = if (state == .blocked) value.kind else null };
}

fn sameReport(a: Report, b: Report) bool {
    return a.state == b.state and a.kind == b.kind;
}

// OpenTUI handles the capability reply. Pylon additionally honors the states
// the terminal advertises, retaining only the last states= field of a reply.
fn acceptedStates(raw: []const u8) ?States {
    const prefix = "\x1b]7501;";
    if (!std.mem.startsWith(u8, raw, prefix) or raw.len > 4096) return null;
    const body = if (std.mem.endsWith(u8, raw, "\x1b\\")) raw[prefix.len .. raw.len - 2] else if (std.mem.endsWith(u8, raw, "\x07")) raw[prefix.len .. raw.len - 1] else return null;
    var fields = std.mem.splitScalar(u8, body, ':');
    if (!std.mem.eql(u8, std.mem.trim(u8, fields.next().?, " "), "?")) return null;
    var states: States = .full;
    while (fields.next()) |field| {
        const eq = std.mem.findScalar(u8, field, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, field[0..eq], " "), "states")) continue;
        states = .empty;
        var names = std.mem.splitScalar(u8, field[eq + 1 ..], ',');
        while (names.next()) |name| {
            if (std.meta.stringToEnum(ReportState, std.mem.trim(u8, name, " "))) |state| states.insert(state);
        }
    }
    return states;
}

// The pinned native setup batches OSC 7501 with the other capability queries.
// Start the reply window only when the startup packet actually carries it.
fn observeStartupQuery(packet: []const u8, now_ns: u64, probe_until: *?u64) void {
    if (std.mem.find(u8, packet, ot.ansi.ANSI.programStatusQuery) != null) {
        probe_until.* = now_ns + 250 * std.time.ns_per_ms;
    }
}

pub const Host = struct {
    a: Allocator,
    io: std.Io,
    ctx: *ot.Context,
    session: ot.context.Handle,
    width: u32,
    height: u32,
    original: std.posix.termios,
    handlers: [signals.len]std.posix.Sigaction,
    input: [8192]u8 = undefined,
    input_len: usize = 0,
    offset: usize = 0,
    input_at: u64 = 0,
    records: [128]Record = undefined,
    payload: [16384]u8 = undefined,
    count: usize = 0,
    record_index: usize = 0,
    name: [1]u8 = undefined,
    paste: std.ArrayList(u8) = .empty,
    deadline: ?u64 = null,

    owned_env: ?*std.process.Environ.Map = null,
    probe_until: ?u64 = null,
    accepted: ?States = null,
    status: Report = .{},
    reported: ?Report = null,

    pub fn init(a: Allocator, io: std.Io) !Host {
        const process_env: std.process.Environ = .{ .block = .{ .slice = std.mem.span(std.c.environ) } };
        const env = try a.create(std.process.Environ.Map);
        errdefer a.destroy(env);
        env.* = try process_env.createMap(a);
        errdefer env.deinit();
        var host = try initWithEnv(a, io, env);
        host.owned_env = env;
        return host;
    }

    /// The renderer borrows env until deinit.
    pub fn initWithEnv(a: Allocator, io: std.Io, env: *const std.process.Environ.Map) !Host {
        const ws = try size();
        const original = try std.posix.tcgetattr(0);
        const ctx = try ot.Context.init(a, io, .{});
        errdefer ctx.deinit() catch {};
        const session = try ctx.createSession(.{ .chunk_size = 65536, .chunk_count = 32, .span_capacity = 32, .control_capacity = 65536 });
        errdefer {
            ctx.cancelSession(session) catch {};
            ctx.destroy(session) catch {};
        }
        try ctx.attachSessionRenderer(session, ws.col, ws.row, .{ .env_map = env });
        var h: Host = .{ .a = a, .io = io, .ctx = ctx, .session = session, .width = ws.col, .height = ws.row, .original = original, .handlers = undefined };
        quit_requested.store(false, .release);
        suspend_requested.store(false, .release);
        const act: std.posix.Sigaction = .{ .handler = .{ .handler = terminalSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for (signals, &h.handlers) |sig, *old| std.posix.sigaction(sig, &act, old);
        errdefer for (signals, &h.handlers) |sig, *old| std.posix.sigaction(sig, old, null);
        try h.enterRaw();
        errdefer restoreTerminal(original);
        try ctx.sessionInputExpect(session, .{ .replies = true });
        try ctx.setupSessionTerminal(session, .{ .mouse_movement = false });
        errdefer h.close() catch {};
        try h.drainOutput(true);
        return h;
    }
    /// std.posix.tcsetattr treats EBADF and EINVAL as unreachable, but either
    /// can happen when the terminal is already gone during shutdown. Restoring
    /// is best-effort then: panicking would abort the exiting process.
    fn restoreTerminal(original: std.posix.termios) void {
        _ = std.c.tcsetattr(0, .FLUSH, &original);
    }
    fn enterRaw(h: *Host) !void {
        var raw = h.original;
        cfmakeraw(&raw);
        try std.posix.tcsetattr(0, .NOW, raw);
    }
    pub fn releaseTerminal(h: *Host) !void {
        try h.ctx.suspendSession(h.session);
        try h.drain();
        try std.posix.tcsetattr(0, .FLUSH, h.original);
    }
    pub fn resumeTerminal(h: *Host) !void {
        try h.enterRaw();
        try h.ctx.resumeSession(h.session);
        try h.drain();
    }
    pub fn suspendJob(h: *Host) !void {
        try h.releaseTerminal();
        // Resume at this instruction after the shell foregrounds the job with SIGCONT.
        const stopped = std.posix.raise(.STOP);
        try h.resumeTerminal();
        try stopped;
    }
    pub fn deinit(h: *Host) void {
        h.close() catch {
            h.ctx.cancelSession(h.session) catch {};
        };
        // Discard queued TUI input when returning to canonical mode. On Darwin
        // an immediate mode change also leaves the PENDIN flag set.
        restoreTerminal(h.original);
        for (signals, &h.handlers) |sig, *old| std.posix.sigaction(sig, old, null);
        h.ctx.destroy(h.session) catch {};
        h.ctx.deinit() catch {};
        h.paste.deinit(h.a);
        if (h.owned_env) |env| {
            env.deinit();
            h.a.destroy(env);
        }
    }
    fn close(h: *Host) !void {
        try h.ctx.beginSessionClose(h.session);
        try h.drain();
    }
    fn now(h: *Host) u64 {
        return @intCast(std.Io.Clock.awake.now(h.io).toNanoseconds());
    }
    pub fn drain(h: *Host) !void {
        try h.drainOutput(false);
    }
    fn drainOutput(h: *Host, startup: bool) !void {
        // One native startup control packet fits in a single output ticket.
        var bytes: [@max(16384, ot.session.control_packet_bytes_max)]u8 = undefined;
        while (true) {
            const result = try h.ctx.pumpSession(h.session, h.now(), 64);
            while (try h.ctx.readOutput(h.session, &bytes)) |ticket| {
                const output = bytes[0..ticket.len];
                if (startup) observeStartupQuery(output, h.now(), &h.probe_until);
                std.Io.File.stdout().writeStreamingAll(h.io, output) catch |err| {
                    try h.ctx.completeOutput(h.session, ticket, .failed);
                    return err;
                };
                try h.ctx.completeOutput(h.session, ticket, .written);
            }
            switch (result.status) {
                .closed, .idle => return,
                .again, .output_pending => continue,
                .wait_until => {
                    const ns = result.deadline_ns.? -| h.now();
                    if (ns > 0) try h.io.sleep(.fromNanoseconds(ns), .awake);
                },
            }
        }
    }
    pub fn copy(h: *Host, bytes: []const u8) !void {
        if (!try h.ctx.writeSessionClipboard(h.session, .clipboard, bytes)) return error.TerminalClipboardUnavailable;
        try h.drain();
    }
    pub fn setStatus(h: *Host, value: Report) !void {
        h.status = value;
        const accepted = h.accepted orelse return;
        const report_value = effective(value, accepted) orelse return;
        if (h.reported) |previous| if (sameReport(previous, report_value)) return;
        try h.ctx.controlSession(h.session, .{ .program_status = .{
            .state = switch (report_value.state) {
                .idle => .idle,
                .working => .working,
                .done => .done,
                .blocked => .blocked,
                .@"error" => .@"error",
            },
            .kind = if (report_value.kind) |kind| switch (kind) {
                .permission => .permission,
                .question => .question,
                .auth => .auth,
            } else null,
            .app = "pylon",
        } });
        try h.drain();
        h.reported = report_value;
    }
    fn feed(h: *Host, now_ns: u64) !void {
        var sink: Sink = .{ .events = &h.records, .payload = &h.payload };
        const f = try h.ctx.sessionInputFeed(h.session, h.input[h.offset..h.input_len], now_ns, &sink);
        h.offset += f.consumed;
        h.count = sink.count;
        h.record_index = 0;
        h.deadline = f.deadline_ns;
    }
    fn event(h: *Host, r: Record) !Event {
        const raw = h.payload[r.raw_offset..][0..r.raw_len];
        const text = h.payload[r.text_offset..][0..r.text_len];
        switch (r.kind) {
            api.OT_INPUT_KEY => {
                if (r.action == api.OT_INPUT_KEY_RELEASE) return .none;
                // Legacy terminals send Alt+Shift+M as ESC M. Preserve the
                // distinction from ESC m before keyName folds ASCII case.
                const shifted_alt = raw.len == 2 and raw[0] == 0x1b and std.ascii.isUpper(raw[1]);
                return .{ .key = .{ .name = keyName(r.code, raw, &h.name), .text = text, .ctrl = r.modifiers & api.OT_INPUT_MOD_CTRL != 0, .shift = shifted_alt or r.modifiers & api.OT_INPUT_MOD_SHIFT != 0, .meta = r.modifiers & (api.OT_INPUT_MOD_ALT | api.OT_INPUT_MOD_META) != 0, .super = r.modifiers & api.OT_INPUT_MOD_SUPER != 0 } };
            },
            api.OT_INPUT_MOUSE => {
                const action: @FieldType(@FieldType(Event, "mouse"), "action") = if (r.action == api.OT_INPUT_MOUSE_DOWN and r.code == 0) .click else if (r.action == api.OT_INPUT_MOUSE_SCROLL and r.code < 2) (if (r.code == 0) .wheel_up else .wheel_down) else return .none;
                return .{ .mouse = .{ .x = r.x, .y = r.y, .action = action } };
            },
            api.OT_INPUT_PASTE => {
                if (r.flags & api.OT_INPUT_PASTE_START != 0) h.paste.clearRetainingCapacity();
                try h.paste.appendSlice(h.a, text);
                if (r.flags & api.OT_INPUT_PASTE_END != 0) return .{ .paste = h.paste.items };
            },
            api.OT_INPUT_REPLY => if (r.flags & api.OT_INPUT_REPLY_FRAGMENT == 0) {
                h.ctx.controlSession(h.session, .{ .capability_response = raw }) catch |err| switch (err) {
                    error.InvalidOptions => return .none,
                    else => return err,
                };
                try h.drain();
                if (h.probe_until) |until| {
                    if (h.input_at > until) {
                        h.probe_until = null;
                    } else if (acceptedStates(raw)) |accepted| {
                        h.probe_until = null;
                        h.accepted = accepted;
                        try h.setStatus(h.status);
                    }
                }
            },
            api.OT_INPUT_FOCUS => return .focus,
            else => {},
        }
        return .none;
    }
    /// Event payloads are borrowed until the next call. A late standalone Esc
    /// resolves even when the terminal sends no more bytes.
    pub fn nextEvent(h: *Host, ms: i32, wake_fd: ?std.posix.fd_t) !Event {
        const end = if (ms < 0) std.math.maxInt(u64) else h.now() + @as(u64, @intCast(ms)) * std.time.ns_per_ms;
        var polled = false;
        while (true) {
            if (quit_requested.load(.acquire)) return .quit;
            if (suspend_requested.swap(false, .acq_rel)) {
                try h.suspendJob();
                return .focus;
            }
            const ws = try size();
            if (ws.col != h.width or ws.row != h.height) {
                try h.ctx.resizeSessionRenderer(h.session, ws.col, ws.row);
                h.width = ws.col;
                h.height = ws.row;
                return .resize;
            }
            while (h.record_index < h.count) {
                const r = h.records[h.record_index];
                h.record_index += 1;
                const ev = try h.event(r);
                if (ev != .none) return ev;
            }
            if (h.offset < h.input_len) {
                try h.feed(h.input_at);
                continue;
            }
            const now_ns = h.now();
            if (h.deadline) |d| if (d <= now_ns) {
                try h.feed(now_ns);
                continue;
            };
            if (polled and now_ns >= end) return .none;
            // Keep long waits responsive to signals and PTY geometry changes.
            const wake = @min(end, h.deadline orelse end, now_ns + 100 * std.time.ns_per_ms);
            const timeout = std.math.divCeil(u64, wake -| now_ns, std.time.ns_per_ms) catch unreachable;
            var fds = [_]std.posix.pollfd{
                .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = wake_fd orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
            };
            const nfds: std.posix.nfds_t = if (wake_fd != null) 2 else 1;
            polled = true;
            const ready = std.c.poll(&fds, nfds, @intCast(timeout));
            switch (std.c.errno(ready)) {
                .SUCCESS => if (ready == 0) continue,
                .INTR => continue,
                else => |err| return std.posix.unexpectedErrno(err),
            }
            if (fds[0].revents == 0) return .none;
            const n = std.c.read(0, &h.input, h.input.len);
            switch (std.c.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return .quit;
                    h.input_len = @intCast(n);
                    h.offset = 0;
                    h.input_at = h.now();
                },
                .INTR => continue,
                .IO => return .quit,
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
    }
};

test "two-argument host initialization rejects redirected output" {
    if (try std.Io.File.stdout().isTty(std.testing.io)) return error.SkipZigTest;
    try std.testing.expectError(error.TerminalSizeUnavailable, Host.init(std.testing.allocator, std.testing.io));
}

test "terminal input preserves key modifiers, mouse coordinates, and fragmented paste" {
    const a = std.testing.allocator;
    const ctx = try ot.Context.init(a, std.testing.io, .{});
    defer ctx.deinit() catch unreachable;
    const session = try ctx.createSession(.{});
    defer {
        ctx.cancelSession(session) catch unreachable;
        ctx.destroy(session) catch unreachable;
    }
    var h: Host = .{ .a = a, .io = std.testing.io, .ctx = ctx, .session = session, .width = 80, .height = 24, .handlers = undefined, .original = undefined };
    defer h.paste.deinit(a);
    const first = "\x03\n\x1b[Z猫\x1b[<0;4;3M\x1b[<65;4;3M\x1b[200~line 1\n\x1b]7501;?\x07";
    @memcpy(h.input[0..first.len], first);
    h.input_len = first.len;
    try h.feed(0);
    try std.testing.expectEqual(7, h.count);
    const ctrl_c = (try h.event(h.records[0])).key;
    try std.testing.expect(ctrl_c.ctrl and ctrl_c.is("c"));
    try std.testing.expect((try h.event(h.records[1])).key.is("linefeed"));
    const tab = (try h.event(h.records[2])).key;
    try std.testing.expect(tab.shift and tab.is("tab"));
    try std.testing.expectEqualStrings("猫", (try h.event(h.records[3])).key.text);
    const click = (try h.event(h.records[4])).mouse;
    try std.testing.expectEqual(.click, click.action);
    try std.testing.expectEqual(3, click.x);
    try std.testing.expectEqual(2, click.y);
    try std.testing.expectEqual(.wheel_down, (try h.event(h.records[5])).mouse.action);
    try std.testing.expectEqual(.none, try h.event(h.records[6]));
    const second = "line 2\x1b[201~\x1b";
    @memcpy(h.input[0..second.len], second);
    h.input_len = second.len;
    h.offset = 0;
    try h.feed(1);
    try std.testing.expectEqual(1, h.count);
    try std.testing.expectEqualStrings("line 1\n\x1b]7501;?\x07line 2", (try h.event(h.records[0])).paste);
    try h.feed(h.deadline.?);
    try std.testing.expectEqual(1, h.count);
    try std.testing.expect((try h.event(h.records[0])).key.is("escape"));
}

test "the startup packet arms the program status reply window only when it carries the query" {
    const ansi = ot.ansi.ANSI;
    var until: ?u64 = null;
    observeStartupQuery(ansi.capabilityQueriesFootIsBroken, 1, &until);
    try std.testing.expectEqual(null, until);
    observeStartupQuery(ansi.capabilityQueries ++ ansi.primaryDeviceAttrs, 1, &until);
    try std.testing.expectEqual(1 + 250 * std.time.ns_per_ms, until.?);
}

test "terminal status reply honors advertised states, empty lists and terminators" {
    const full = acceptedStates("\x1b]7501;?\x1b\\").?;
    try std.testing.expect(full.contains(.@"error") and full.contains(.done) and full.contains(.blocked));
    const restricted = acceptedStates("\x1b]7501; ? :states=done:future=1: states = working, idle\x07").?;
    try std.testing.expect(restricted.contains(.idle) and restricted.contains(.working));
    try std.testing.expect(!restricted.contains(.done) and !restricted.contains(.blocked));
    try std.testing.expect(!acceptedStates("\x1b]7501;?:states=\x07").?.contains(.idle));
    try std.testing.expectEqual(null, acceptedStates("\x1b]7501;state=done\x1b\\"));
    try std.testing.expectEqual(null, acceptedStates("\x1b]7501;?"));
}

test "program status reports turn state, and decisions block the agent" {
    var s = @import("state/state.zig").State.init(std.testing.allocator);
    defer s.deinit();
    _ = try s.applyLine("{\"type\":\"session.attached\",\"payload\":{\"session_id\":\"s\"}}");
    try std.testing.expectEqual(Report{ .state = .idle }, report(&s));
    _ = try s.applyLine("{\"type\":\"daemon.status\",\"session_id\":\"s\",\"payload\":{\"state\":\"running\"}}");
    try std.testing.expectEqual(Report{ .state = .working }, report(&s));
    _ = try s.applyLine("{\"type\":\"approval.request\",\"session_id\":\"s\",\"payload\":{\"call_id\":\"a\"}}");
    try std.testing.expectEqual(Report{ .state = .blocked, .kind = .permission }, report(&s));
    _ = try s.applyLine("{\"type\":\"approval.resolved\",\"session_id\":\"s\",\"payload\":{\"call_id\":\"a\"}}");
    try std.testing.expectEqual(Report{ .state = .working }, report(&s));
    _ = try s.applyLine("{\"type\":\"question.request\",\"session_id\":\"s\",\"payload\":{\"call_id\":\"q\",\"question\":\"which?\",\"options\":[\"a\",\"b\"]}}");
    try std.testing.expectEqual(Report{ .state = .blocked, .kind = .question }, report(&s));
    _ = try s.applyLine("{\"type\":\"question.resolved\",\"session_id\":\"s\",\"payload\":{\"call_id\":\"q\"}}");
    _ = try s.applyLine("{\"type\":\"turn.finished\",\"session_id\":\"s\",\"payload\":{\"outcome\":\"completed\"}}");
    _ = try s.applyLine("{\"type\":\"daemon.status\",\"session_id\":\"s\",\"payload\":{\"state\":\"idle\"}}");
    try std.testing.expectEqual(Report{ .state = .done }, report(&s));
}

test "effective program status falls back to an advertised state and drops stray kinds" {
    const herdr = acceptedStates("\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\").?;
    try std.testing.expectEqual(Report{ .state = .blocked, .kind = .question }, effective(.{ .state = .blocked, .kind = .question }, herdr).?);
    try std.testing.expectEqual(Report{ .state = .working }, effective(.{ .state = .working, .kind = .permission }, herdr).?);
    try std.testing.expectEqual(null, effective(.{ .state = .working }, acceptedStates("\x1b]7501;?:states=\x1b\\").?));
    const no_error = acceptedStates("\x1b]7501;?:states=idle,working\x1b\\").?;
    try std.testing.expectEqual(Report{ .state = .idle }, effective(.{ .state = .@"error" }, no_error).?);
    try std.testing.expectEqual(Report{ .state = .idle }, effective(.{ .state = .blocked, .kind = .permission }, no_error).?);
}
