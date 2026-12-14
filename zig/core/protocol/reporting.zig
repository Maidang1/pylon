//! Only metadata and action names cross this control surface. Endpoints and
//! credentials are local to the daemon or CLI process.
const std = @import("std");

pub const Channel = enum { telemetry, traces };
pub const Action = enum { status, on, off, login, upload, upload_all };
pub const Request = struct { channel: Channel, action: Action = .status };
pub const Result = struct { channel: Channel, action: Action, ok: bool, message: []const u8 };

pub fn parse(channel: Channel, args: []const u8) ?Action {
    const eq = std.mem.eql;
    if (args.len == 0 or eq(u8, args, "status")) return .status;
    if (eq(u8, args, "on") or eq(u8, args, "enable")) return .on;
    if (eq(u8, args, "off") or eq(u8, args, "disable")) return .off;
    if (channel == .traces) {
        if (eq(u8, args, "upload") or eq(u8, args, "upload-current")) return .upload;
        if (eq(u8, args, "upload-all")) return .upload_all;
        if (eq(u8, args, "login")) return .login;
    }
    return null;
}
