//! One fold shared by live requests, root journal replay and archived RLM nodes.
const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const wire = @import("../../core/protocol/usage.zig");
const pricing = @import("../llm/pricing.zig");
const Allocator = std.mem.Allocator;

pub const Ledger = struct {
    own: wire.Totals = .{},
    models: std.ArrayList(wire.Model) = .empty,
    cache_reported: bool = false,

    pub fn deinit(self: *Ledger, a: Allocator) void {
        for (self.models.items) |row| {
            a.free(row.provider);
            a.free(row.model);
        }
        self.models.deinit(a);
    }

    fn bucket(self: *Ledger, a: Allocator, provider: []const u8, model: []const u8) !*wire.Totals {
        for (self.models.items) |*row| if (row.matches(provider, model)) return &row.usage;
        const p = try a.dupe(u8, provider);
        errdefer a.free(p);
        const m = try a.dupe(u8, model);
        errdefer a.free(m);
        const row = try self.models.addOne(a);
        row.* = .{ .provider = p, .model = m };
        return &row.usage;
    }

    pub fn add(self: *Ledger, a: Allocator, row: pricing.Record) !void {
        const delta = wire.Totals{
            .input_tokens = row.input_tokens orelse 0,
            .output_tokens = row.output_tokens orelse 0,
            .cache_read_tokens = row.cache_read_tokens orelse 0,
            .cache_creation_tokens = row.cache_creation_tokens orelse 0,
            .requests = 1,
            .unpriced_requests = @intFromBool(row.cost_usd == null),
            .known_cost_usd = row.cost_usd orelse .{},
        };
        self.own.add(delta);
        self.cache_reported = self.cache_reported or row.cache_read_tokens != null or row.cache_creation_tokens != null;
        (try self.bucket(a, row.provider, row.model)).add(delta);
    }

    fn count(obj: std.json.ObjectMap, key: []const u8) ?u64 {
        return @intCast(@max(0, frames.getIntField(obj, key) orelse return null));
    }

    pub fn replay(self: *Ledger, a: Allocator, obj: std.json.ObjectMap) !void {
        // Old rows have neither model identity nor a price. Do not guess
        // from the currently selected model, even when its rate is known.
        const cost = if (obj.get("cost_usd")) |v| std.json.parseFromValueLeaky(wire.Cost, a, v, .{ .ignore_unknown_fields = true }) catch null else null;
        try self.add(a, .{
            .provider = frames.getStringField(obj, "provider") orelse "unknown",
            .model = frames.getStringField(obj, "model") orelse "unknown",
            .service_tier = .auto,
            .input_tokens = count(obj, "input_tokens"),
            .output_tokens = count(obj, "output_tokens"),
            .cache_read_tokens = count(obj, "cache_read_tokens"),
            .cache_creation_tokens = count(obj, "cache_creation_tokens"),
            .cache_write_1h_tokens = count(obj, "cache_write_1h_tokens"),
            .cost_usd = cost,
        });
    }

    /// Caller owns the arena. Snapshot data outlives the session lock or
    /// the journal scan and cannot borrow either one's model names.
    pub fn snapshot(self: *const Ledger, arena: Allocator) !wire.Billing {
        const rows = try arena.dupe(wire.Model, self.models.items);
        for (rows) |*row| {
            row.provider = try arena.dupe(u8, row.provider);
            row.model = try arena.dupe(u8, row.model);
        }
        return .{ .own = self.own, .by_model = rows };
    }
};
