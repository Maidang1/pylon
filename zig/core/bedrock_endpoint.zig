//! Shared by account discovery, catalog requests and inference.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const S = []const u8;

pub fn value(env: ?*const Env, name: S) ?S {
    const s = (env orelse return null).get(name) orelse return null;
    return if (s.len > 0) s else null;
}

pub fn regionFromEnv(env: ?*const Env) S {
    return value(env, "AWS_REGION") orelse value(env, "AWS_DEFAULT_REGION") orelse "us-east-1";
}

pub fn validRegion(region: S) bool {
    for (region) |ch| switch (ch) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return region.len != 0;
}

pub fn endpoint(a: Allocator, env: ?*const Env) ![]u8 {
    const region = regionFromEnv(env);
    if (!validRegion(region)) return error.InvalidBedrockRegion;
    return a.print("https://bedrock-runtime.{s}.amazonaws.com", .{region});
}
