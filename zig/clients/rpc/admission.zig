//! Ownership of unsent input on one Prime controller connection. A pause
//! never recalls work already accepted by another client or by pylond.
const std = @import("std");
const core = @import("../shared/client.zig");
const A = std.mem.Allocator;
const S = []const u8;
const eq = core.eq;

const Lease = struct { id: S, owner: S, key: S };

pub const Pauses = struct {
    leases: std.ArrayList(Lease) = .empty,

    pub fn held(self: *const Pauses) bool {
        return self.leases.items.len != 0;
    }

    fn add(self: *Pauses, a: A, row: Lease) !S {
        const id = try a.dupe(u8, row.id);
        try self.leases.append(a, .{ .id = id, .key = try a.dupe(u8, row.key), .owner = try a.dupe(u8, row.owner) });
        return id;
    }

    pub fn copy(self: *Pauses, a: A, other: Pauses) !void {
        for (other.leases.items) |row| _ = try self.add(a, row);
    }

    pub fn acquire(self: *Pauses, a: A, ctx: *core.Context, owner: S, key: S) !S {
        for (self.leases.items) |row| if (eq(row.owner, owner) and eq(row.key, key)) return row.id;
        return self.add(a, .{ .id = try core.uuid(ctx), .key = key, .owner = owner });
    }

    pub fn detach(self: *Pauses, owner: S) bool {
        const held_before = self.held();
        var i: usize = 0;
        while (i < self.leases.items.len) {
            if (eq(self.leases.items[i].owner, owner)) {
                _ = self.leases.swapRemove(i);
            } else i += 1;
        }
        return held_before and !self.held();
    }

    pub fn release(self: *Pauses, id: S, owner: S) error{ForeignOwner}!bool {
        for (self.leases.items, 0..) |row, i| {
            if (!eq(row.id, id)) continue;
            if (!eq(row.owner, owner)) return error.ForeignOwner;
            _ = self.leases.swapRemove(i);
            return !self.held();
        }
        return false;
    }
};
