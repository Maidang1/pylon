//! Dollar estimates for reported model usage. Existing input_tokens includes
//! cache reads and writes. They are subtracted only for per-rate accounting.
const std = @import("std");

pub const Cost = struct {
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
    total: f64 = 0,

    pub fn add(self: *Cost, other: Cost) void {
        inline for (comptime std.meta.fieldNames(Cost)) |key| @field(self, key) += @field(other, key);
    }
};

pub const Totals = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_creation_tokens: u64 = 0,
    requests: u64 = 0,
    unpriced_requests: u64 = 0,
    /// A subtotal if any request lacked rates or usage.
    known_cost_usd: Cost = .{},

    pub fn add(self: *Totals, other: Totals) void {
        inline for (comptime std.meta.fieldNames(Totals)) |key| {
            if (@FieldType(Totals, key) == u64) @field(self, key) += @field(other, key);
        }
        self.known_cost_usd.add(other.known_cost_usd);
    }

    pub fn uncached(self: Totals) u64 {
        return self.input_tokens -| self.cache_read_tokens -| self.cache_creation_tokens;
    }
};

pub const Model = struct {
    provider: []const u8,
    model: []const u8,
    usage: Totals = .{},

    pub fn matches(self: Model, provider: []const u8, model: []const u8) bool {
        return std.mem.eql(u8, self.provider, provider) and std.mem.eql(u8, self.model, model);
    }
};

/// Only this session's own requests. Every descendant has its own billing
/// record, so a tree total sums the flat node list once.
pub const Billing = struct {
    own: Totals = .{},
    by_model: []const Model = &.{},
};
