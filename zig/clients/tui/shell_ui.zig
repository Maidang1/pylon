//! Live and settled rlm.bash handles in the attached Python kernel.
const std = @import("std");
const j = @import("state/state_json.zig");
const State = @import("state/state.zig").State;
const Key = @import("prompt.zig").Key;
const clean = @import("factory_files.zig").clean;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub fn row(a: Allocator, item: Value) ![]const u8 {
    const exit = j.get(item, "exitCode");
    const status = j.text(item, "status");
    // A foreground command may have exited while the process group still runs.
    const label = if (exit == .integer and !std.mem.eql(u8, status, "running")) try a.print("exit {d}", .{exit.integer}) else status;
    return a.print("{s} · pid {d} · {d}ms{s} · {s}", .{
        label,                                        j.int(item, "pid"), j.int(item, "durationMs"),
        if (j.flag(item, "persistent")) " · persistent" else "",
        try clean(a, j.text(item, "command"), false),
    });
}

pub fn details(a: Allocator, s: *State, item: Value) ![]const u8 {
    if (item == .null) return if (s.panels.get(.shells) == .null) "Reading the kernel job list…" else "No kernel Bash jobs in this session.";
    const tail = if (s.panels.shell_tail) |parsed| parsed.value else Value.null;
    const output = if (!std.mem.eql(u8, j.text(tail, "activity_id"), j.text(item, "id")))
        "Press Enter to read the last 50 lines."
    else if (j.text(tail, "tail").len == 0)
        "No output yet."
    else
        try clean(a, j.text(tail, "tail"), true);
    return a.print("{s}\n{s}\n{s}", .{ j.text(item, "startedAt"), try clean(a, j.text(item, "command"), true), output });
}

pub fn key(p: anytype, s: *State, item: Value, k: Key, enter: bool) !void {
    const id = j.text(item, "id");
    if (p.expanded) {
        if (k.is("y")) {
            p.expanded = false;
            if (std.mem.eql(u8, id, p.draft.items))
                try s.request("kernel.bash", .{ .action = .kill, .activity_id = id });
        }
        return;
    }
    if (k.is("k") and std.mem.eql(u8, j.text(item, "status"), "running")) {
        p.draft.clearRetainingCapacity();
        try p.draft.appendSlice(p.alloc, id);
        p.expanded = true;
    } else if (enter or k.is("m")) {
        p.detail_scroll = 0;
        const lines: u8 = if (enter) 50 else 200;
        try s.request("kernel.bash", .{ .action = .tail, .activity_id = id, .lines = lines });
    }
}
