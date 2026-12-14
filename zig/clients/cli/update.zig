//! Updates follow Pylon's npm distribution, including its platform packages.
const std = @import("std");
const core = @import("../shared/client.zig");
const Channel = @import("../shared/update_channel.zig").Channel;
const host = @import("host.zig");
const fs = @import("../../core/fs.zig");
const eq = core.eq;
const S = []const u8;
const Context = core.Context;
const package = "@madinah/pylon-agent";
const usage = "Usage: pylon-agent update [--check] [--nightly|--stable] [--force] | --rollback | --archive FILE [--source URL]";

const Options = struct {
    check: bool = false,
    force: bool = false,
    rollback: bool = false,
    channel: ?Channel = null,
    archive: ?S = null,
    source: ?S = null,

    fn parse(args: []const S) ?Options {
        var opts: Options = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(arg, "--check")) opts.check = true else if (eq(arg, "--force")) opts.force = true else if (eq(arg, "--rollback")) opts.rollback = true else if (eq(arg, "--stable") or eq(arg, "--nightly")) {
                if (opts.channel != null) return null;
                opts.channel = if (eq(arg, "--stable")) .stable else .nightly;
            } else if (eq(arg, "--archive") or eq(arg, "--source")) {
                i += 1;
                if (i >= args.len or args[i].len == 0 or args[i][0] == '-') return null;
                if (eq(arg, "--archive")) opts.archive = args[i] else opts.source = args[i];
            } else return null;
        }
        if (opts.check and (opts.force or opts.archive != null or opts.rollback)) return null;
        if (opts.rollback and (opts.archive != null or opts.channel != null)) return null;
        if (opts.source) |source| {
            const uri = std.Uri.parse(source) catch return null;
            if (opts.archive == null or uri.host == null or uri.user != null or (!eq(uri.scheme, "http") and !eq(uri.scheme, "https"))) return null;
        }
        return opts;
    }
};

const Receipt = struct {
    previous: ?S = null,
    installed: S,
    channel: Channel,
    source: ?S = null,
};

fn confirmSwitch(ctx: *Context) !bool {
    const input = std.Io.File.stdin();
    if (!try input.isTty(ctx.io)) return ctx.fail("Usage: update --nightly --force to switch to pre-release builds without a terminal");
    try ctx.err("Nightly builds may be unstable. Switch to nightly and install? [y/N] ");
    var buf: [32]u8 = undefined;
    const n = input.readStreaming(ctx.io, &.{&buf}) catch return false;
    const answer = std.mem.trim(u8, buf[0..n], " \t\r\n");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}

fn archiveTarget(ctx: *Context, file: S) !S {
    const path = try core.path(ctx, file);
    const result = try core.run(ctx, &.{ "tar", "-xOzf", path, "package/package.json" });
    if (!result.term.success()) return ctx.fail("Expected a Pylon npm tarball (.tgz) containing package/package.json");
    const metadata = std.json.parseFromSliceLeaky(core.Value, ctx.allocator, result.stdout, .{ .ignore_unknown_fields = true }) catch return ctx.fail("Invalid archive metadata");
    if (!eq(core.text(metadata, "name"), package)) return ctx.fail("Archive is not an @madinah/pylon-agent release");
    _ = std.SemanticVersion.parse(core.text(metadata, "version")) catch return ctx.fail("Invalid archive version");
    return path;
}

fn installedVersion(ctx: *Context, binary: S) ?S {
    const result = core.run(ctx, &.{ binary, "--version" }) catch return null;
    if (!result.term.success()) return null;
    const line = std.mem.trim(u8, result.stdout, " \n\r\t");
    if (!std.mem.startsWith(u8, line, "pylon ")) return null;
    const ver = std.mem.trimStart(u8, line[6..], "v");
    return if (ver.len != 0) ver else null;
}

pub fn run(ctx: *Context, args: []const S) !u8 {
    const opts = Options.parse(args) orelse return ctx.fail(usage);
    const a = ctx.allocator;
    const current = try Channel.read(a, ctx.io, ctx.paths.home);
    const channel = opts.channel orelse current;
    var target: S = try a.print(package ++ "@{s}", .{channel.tag()});
    if (opts.check) return host.checkUpdate(ctx, target, channel.tag());
    if (channel == .nightly and current != channel and !opts.force and !try confirmSwitch(ctx)) {
        try ctx.out("Update cancelled.\n");
        return 0;
    }
    const receipt_path = try std.fs.path.join(a, &.{ ctx.paths.home, "update-receipt.json" });
    if (opts.rollback) {
        const bytes = std.Io.Dir.cwd().readFileAlloc(ctx.io, receipt_path, a, .limited(65536)) catch |err| switch (err) {
            error.FileNotFound => return ctx.fail("No previous release recorded"),
            else => return err,
        };
        const receipt = try std.json.parseFromSliceLeaky(Receipt, a, bytes, .{});
        const version = receipt.previous orelse return ctx.fail("No previous release recorded");
        _ = std.SemanticVersion.parse(version) catch return ctx.fail("Invalid previous version");
        target = try a.print(package ++ "@{s}", .{version});
    } else if (opts.archive) |file| target = try archiveTarget(ctx, file);
    const prefix = try core.run(ctx, &.{ "npm", "prefix", "-g" });
    if (!prefix.term.success()) return ctx.fail("Could not locate the global npm prefix");
    const binary = try std.fs.path.join(a, &.{ std.mem.trim(u8, prefix.stdout, " \r\n"), "bin", "pylon-agent" });
    const before = installedVersion(ctx, binary);
    try ctx.env.put("npm_config_ignore_scripts", "true");
    const install = &[_]S{ "npm", "install", "-g", "--include=optional", target };
    if (try host.inherit(ctx, install) != 0) return ctx.fail("npm install failed");
    const after = installedVersion(ctx, binary) orelse return ctx.fail("The installed Pylon executable did not report a version");
    const help = try core.run(ctx, &.{ binary, "--help" });
    if (!help.term.success() or std.mem.indexOf(u8, help.stdout, "pylon-agent daemon restart") == null) return ctx.fail("The installed npm release does not support daemon restart");
    if (before == null or !eq(before.?, after)) {
        const receipt: Receipt = .{ .previous = before, .installed = after, .channel = channel, .source = opts.source };
        try fs.atomicWriteFile(a, ctx.io, receipt_path, try core.stringify(a, receipt), .fromMode(0o600));
    }
    if (opts.channel != null) try channel.write(a, ctx.io, ctx.paths.home);
    try ctx.print("Installed Pylon {s} ({s}).\n", .{ after, @tagName(channel) });
    if (ctx.env.get("PYLON_TUI_UPDATING") != null) return 0;
    if (try host.inherit(ctx, &.{ binary, "daemon", "restart" }) != 0) return ctx.fail("Installed the npm release, but daemon restart failed");
    return 0;
}

test "update flags reject conflicting operations before an install" {
    try std.testing.expect(Options.parse(&.{ "--nightly", "--force" }).?.channel == .nightly);
    try std.testing.expect(Options.parse(&.{ "--rollback", "--stable" }) == null);
    try std.testing.expect(Options.parse(&.{ "--archive", "file", "--source", "https://example.org/pylon" }) != null);
    try std.testing.expect(Options.parse(&.{ "--source", "https://example.org/pylon" }) == null);
}
