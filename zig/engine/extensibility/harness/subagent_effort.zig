//! Optional guidance for the current session. The kernel enforces the depth limit.
const std = @import("std");
const Effort = @import("../../../core/protocol/frames.zig").SubagentEffort;

pub fn write(w: *std.Io.Writer, effort: ?Effort) !void {
    const level = effort orelse return;
    try w.print("\n\n## Subagent effort: {s}\n", .{@tagName(level)});
    switch (level) {
        .off => try w.writeAll("Work in this session. Delegate only if the user explicitly asks for subagents.\n"),
        .low => try w.writeAll("Work directly by default. Use `await rlm.spawn(task, name=name)` for at most one or two isolated subtasks that require substantial context.\n"),
        .medium, .high => {
            try w.writeAll(if (level == .high)
                "1. Early in a multi-part task, audit or investigation, give 2-4 workers independent scopes. Keep simple lookups local. Respect the user's limits on delegation.\n"
            else
                "1. Delegate in parallel when two or more files, modules or questions can be handled independently. Keep single lookups local. Respect the user's limits on delegation.\n");
            try w.writeAll(
                \\2. Give each worker a unique name, a clear prompt and disjoint files in specs. Launch with `handles = await rlm.spawn_many(specs, max_concurrency=8)`.
                \\3. Share findings with `await rlm.board.post(topic, message)` and `await rlm.board.read(topic)`.
                \\
            );
            if (level == .high) try w.writeAll("   For shared work, check `(await rlm.board.claim(key))[\"acquired\"]` before starting and `await rlm.board.release(key)` when done.\n");
            try w.writeAll("4. Inspect `await rlm.collect(handles, timeout_ms=120000, wait_any=True)`. Collect remaining queued or running tasks again, check failures, integrate findings and verify the result yourself.\n");
        },
    }
}
