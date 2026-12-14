//! The SDK checks the machine before registration and again at admission.
//! Only the owning root can resolve these entries. Running drivers restore a
//! private copy of the admitted spec, independent of registry edits.
const std = @import("std");
const core = @import("../../core/values.zig");
const fs = @import("../../core/fs.zig");
const Session = @import("../session/session.zig").Session;
const Value = std.json.Value;
const eq = core.eq;
const Action = enum { spec_get, spec_list, spec_create, spec_update, spec_delete };

/// Called under factory_mutex, in the same critical section as the opt-in check.
pub fn call(s: *Session, a: std.mem.Allocator, args: Value, enabled: bool) ![]u8 {
    const action = std.meta.stringToEnum(Action, core.text(args, "action")) orelse return error.UnknownFactoryOperation;
    if (!enabled and action != .spec_list and action != .spec_get) return error.FactoryDisabled;
    const path = try std.fs.path.join(a, &.{ s.artifact_dir, "factory-specs.json" });
    const data = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => "[]",
        else => return err,
    };
    var entries = std.ArrayList(Value).fromOwnedSlice(try std.json.parseFromSliceLeaky([]Value, a, data, .{}));
    if (action == .spec_list) return std.json.Stringify.valueAlloc(s.allocator, entries.items, .{});
    const id = core.text(args, "id");
    if (id.len == 0) return error.MissingFactorySpecId;
    const index: ?usize = for (entries.items, 0..) |row, i| {
        if (eq(core.text(row, "id"), id)) break i;
    } else null;
    const entry = core.field(args, "entry");
    switch (action) {
        .spec_list => unreachable,
        .spec_get => return std.json.Stringify.valueAlloc(s.allocator, if (index) |i| entries.items[i] else Value.null, .{}),
        .spec_create, .spec_update => {
            if (!eq(core.text(entry, "id"), id) or !eq(core.text(entry, "kind"), "factory") or
                core.field(entry, "arguments") != .object) return error.InvalidFactorySpec;
            if (action == .spec_create) {
                if (index != null) return error.FactorySpecExists;
                try entries.append(a, entry);
            } else {
                entries.items[index orelse return error.UnknownFactorySpec] = entry;
            }
        },
        .spec_delete => _ = entries.orderedRemove(index orelse return s.allocator.dupe(u8, "false")),
    }
    try fs.atomicWriteFile(a, s.rt.io, path, try core.stringify(a, entries.items), .fromMode(0o600));
    if (action == .spec_delete) return s.allocator.dupe(u8, "true");
    return std.json.Stringify.valueAlloc(s.allocator, entry, .{});
}
