//! Launch settings live in the terminal. Only ordinary model prompts carry
//! gates. A different session must never inherit a previous session's commands.
const std = @import("std");
const Config = @import("../../../core/protocol/autonomous.zig").Config;
const j = @import("state_json.zig");
const S = []const u8;
const eq = std.mem.eql;

pub const Mode = struct {
    options: ?Config = null,
    supported: bool = false,
    announced: bool = false,
    in_flight: bool = false,
    last: ?S = null,

    pub fn ready(self: *Mode, s: anytype, payload: j.Value) !void {
        self.supported = j.flag(payload, "turn_autonomous");
        if (self.options == null or self.announced) return;
        self.announced = true;
        if (!self.supported) return s.notice("Restart pylond to use autonomous mode.");
        try self.describe(s);
    }

    fn describe(self: Mode, s: anytype) !void {
        const cfg = self.options.?;
        try s.noticeFmt("Autonomous mode · {d} gates · {d} continuations · {d} turns · {d} tokens · {d} ms. Use /autonomous off to stop.", .{
            cfg.gates.len, cfg.max_continuations, cfg.max_turns, cfg.max_tokens, cfg.timeout_ms,
        });
        if (self.last) |last| try s.notice(last);
    }

    pub fn submit(self: *Mode, s: anytype, text: S, images: []const S) !void {
        if (!self.supported) return s.notice("Restart pylond to use autonomous mode.");
        if (self.options.?.gates.len != 0 and eq(u8, s.mode, "plan")) return s.notice("Leave plan mode before running autonomous gates.");
        try s.request("prompt.submit", .{
            .text = text,
            .literal = true,
            .images = if (images.len > 0) images else @as(?[]const S, null),
            .web_search = s.web_search,
            .autonomous = self.options,
        });
        self.in_flight = true;
        s.pending_turn = true;
        s.pending_echo_text = if (images.len == 0) try s.str(text) else try s.a().print("[Images: {d}] {s}", .{ images.len, text });
    }

    pub fn observe(self: *Mode, s: anytype, payload: j.Value) !void {
        const info = j.get(payload, "autonomous");
        if (info != .object) return;
        self.last = try s.a().print("Last autonomous run · {s} · {d} continuations · {d} turns · {d} tokens", .{
            j.text(info, "reason"), j.int(info, "continuations_used"), j.int(info, "turns_used"), j.int(info, "tokens_used"),
        });
    }

    /// Existing objective and goal-control forms still use the task parser.
    pub fn control(self: *Mode, s: anytype, args: S) !bool {
        if (eq(u8, args, "on")) {
            if (!self.supported) {
                try s.notice("Restart pylond to use autonomous mode.");
                return true;
            }
            if (self.options == null) self.options = .{};
            self.announced = true;
            try self.describe(s);
            return true;
        }
        if (self.options == null) return false;
        if (eq(u8, args, "off")) {
            if (self.in_flight and (s.busy or s.pending_turn)) try s.request("stream.interrupt", .{});
            self.options = null;
            self.in_flight = false;
            try s.notice("Autonomous mode off.");
        } else if (args.len == 0 or eq(u8, args, "status")) {
            try self.describe(s);
        } else return false;
        return true;
    }
};
