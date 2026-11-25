const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 1. 保留现有共享库：产物在 zig-out/lib/libagent.dylib
    const lib_mod = b.createModule(.{
        .root_source_file = b.path("agent.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const lib = b.addLibrary(.{
        .name = "agent",
        .linkage = .dynamic,
        .root_module = lib_mod,
    });
    b.installArtifact(lib);

    // 2. 新增核心守护进程可执行文件：产物在 zig-out/bin/agentd
    const daemon_mod = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const daemon_exe = b.addExecutable(.{
        .name = "agentd",
        .root_module = daemon_mod,
    });
    b.installArtifact(daemon_exe);

    // 3. 单元测试套件（同时覆盖原有 FFI 引擎与新 Daemon/PTC/Session/Harness 模块）
    const agent_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("agent.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const daemon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });

    const run_agent_tests = b.addRunArtifact(agent_tests);
    const run_daemon_tests = b.addRunArtifact(daemon_tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_agent_tests.step);
    test_step.dependOn(&run_daemon_tests.step);
}
