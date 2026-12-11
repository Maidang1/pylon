//! Offline hook inspection interface used by the native CLI.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Event = enum {
    SessionStart,
    UserPromptSubmit,
    PreToolUse,
    PostToolUse,
    Stop,
    SubagentStop,
    Notification,
    PreCompact,

    pub fn fromString(s: []const u8) ?Event {
        return std.meta.stringToEnum(Event, s);
    }

    pub fn toString(self: Event) []const u8 {
        return @tagName(self);
    }

    pub fn canBlock(self: Event) bool {
        return switch (self) {
            .PreToolUse, .UserPromptSubmit, .Stop, .SubagentStop => true,
            .SessionStart, .PostToolUse, .Notification, .PreCompact => false,
        };
    }
};

pub const Sample = struct {
    event: Event,
    tool: []const u8,
    input: std.json.ObjectMap,
    prompt: []const u8,
};

pub const Run = struct {
    command: []const u8,
    source: []const u8,
    plugin: ?[]const u8,
    exit_code: i64,
    timed_out: bool,
    duration_ms: i64,
    decision: []const u8,
    reason: []const u8,
};

pub const Report = struct {
    event: []const u8,
    decision: []const u8,
    reason: []const u8,
    additional_context: []const u8,
    updated_input: ?[]const u8,
    runs: []const Run,
    diagnostics: []const []const u8,
};

pub const Service = struct {
    list: *const fn (Allocator, std.Io, []const u8, []const u8, ?[]const u8) anyerror![]u8,
    inspect: *const fn (Allocator, std.Io, []const u8, []const u8, ?[]const u8, *const std.process.Environ.Map, Sample) anyerror![]u8,
};
