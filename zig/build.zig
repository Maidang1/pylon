const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Daemon executable: zig-out/bin/pylond
    const daemon_mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const daemon_exe = b.addExecutable(.{
        .name = "pylond",
        .root_module = daemon_mod,
    });
    b.installArtifact(daemon_exe);

    // Unit tests for every module reachable from main.zig
    const daemon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const run_daemon_tests = b.addRunArtifact(daemon_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_daemon_tests.step);

    const opentui = b.dependency("opentui", .{
        .target = target,
        .optimize = optimize,
        .video = false,
    });
    const tui_mod = b.createModule(.{
        .root_source_file = b.path("tui/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    tui_mod.addImport("opentui", opentui.module("opentui"));
    const tui = b.addExecutable(.{ .name = "pylon-tui", .root_module = tui_mod });
    b.installArtifact(tui);
    const tui_tests = b.addRunArtifact(b.addTest(.{ .root_module = tui_mod }));
    test_step.dependOn(&tui_tests.step);
    b.step("test-tui", "Run native terminal client tests").dependOn(&tui_tests.step);
}
