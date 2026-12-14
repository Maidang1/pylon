const std = @import("std");
const core = @import("../shared/client.zig");
const messages = @import("messages.zig");
const S = []const u8;
const V = core.Value;
const eq = core.eq;
const text = core.text;
const num = core.integer;
const field = core.field;
const heap = std.heap.smp_allocator;

fn optional(s: S) ?S {
    return if (s.len == 0) null else s;
}

/// Prime's picker accepts complete pa_types::ai::Model rows. Only public
/// metadata crosses the RPC boundary, never a provider config or auth grant.
pub const ModelCatalog = struct {
    const auth = @import("../../core/provider_auth.zig");
    const prices = @import("../../core/model_prices.zig");
    const A = std.mem.Allocator;
    const Levels = std.json.ArrayHashMap(?S);
    const levels = [_]S{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    const Input = enum { text, image, video };
    const Cost = struct {
        input: f64 = 0,
        output: f64 = 0,
        cacheRead: f64 = 0,
        cacheWrite: f64 = 0,
    };
    const Model = struct {
        id: S,
        provider: S,
        name: S,
        api: S,
        baseUrl: S,
        reasoning: bool = false,
        thinkingLevelMap: ?Levels = null,
        input: []const Input = &.{.text},
        cost: Cost = .{},
        contextWindow: u64 = 128_000,
        maxTokens: u64 = 16_384,
        maxTokensExplicit: ?bool = null,

        fn less(_: void, left: Model, right: Model) bool {
            if (eq(left.provider, right.provider)) return std.mem.lessThan(u8, left.id, right.id);
            return std.mem.lessThan(u8, left.provider, right.provider);
        }

        fn describe(m: *Model, a: A, meta: V, reported: V, cfg: anytype, overrides: ?V) !void {
            m.name = optional(text(meta, "name")) orelse m.id;
            if (num(meta, "contextWindow") > 0) m.contextWindow = @intCast(num(meta, "contextWindow"));
            if (num(meta, "maxTokens") > 0) {
                m.maxTokens = @intCast(num(meta, "maxTokens"));
                m.maxTokensExplicit = true;
            }
            const input = field(meta, "input");
            if (input == .array and input.array.items.len != 0)
                m.input = try std.json.parseFromValueLeaky([]const Input, a, input, .{});
            const cost = field(meta, "cost");
            const custom = try prices.custom(a, overrides, cfg);
            if (custom == null and cost == .object) {
                m.cost = try std.json.parseFromValueLeaky(Cost, a, cost, .{ .ignore_unknown_fields = true });
            } else if (custom orelse prices.find(cfg)) |rate| {
                m.cost = .{
                    .input = rate.input,
                    .output = rate.output,
                    .cacheRead = rate.cache_read orelse 0,
                    .cacheWrite = rate.cache_write orelse 0,
                };
            }

            const declared = field(meta, "reasoning");
            const map = field(meta, "thinkingLevelMap");
            const local = field(meta, "reasoning_levels");
            const known = if (local == .array) local else reported;
            var mapped: Levels = .{};
            if (map == .object) {
                for (levels) |level| {
                    const v = map.object.get(level) orelse continue;
                    if (v != .string and v != .null) continue;
                    try mapped.map.put(a, level, if (v == .string) v.string else null);
                    if (v == .string and !eq(level, "off")) m.reasoning = true;
                }
            } else if (known == .array and !(declared == .bool and !declared.bool)) {
                // A missing key in a Prime map can enable a default level.
                // Explicitly disable levels the provider did not advertise.
                for (levels) |level| try mapped.map.put(a, level, null);
                for (known.array.items) |item| {
                    if (item != .string) continue;
                    const level = if (eq(item.string, "none")) "off" else item.string;
                    if (mapped.map.getPtr(level)) |entry| {
                        entry.* = item.string;
                        if (!eq(level, "off")) m.reasoning = true;
                    }
                }
            }
            if (declared == .bool) m.reasoning = declared.bool;
            if (mapped.map.count() != 0) m.thinkingLevelMap = mapped;
        }
    };

    fn api(protocol: auth.Protocol) S {
        return switch (protocol) {
            .responses => "openai-responses",
            .chat_completions => "openai-completions",
            .anthropic => "anthropic-messages",
            .google => "google-generative-ai",
            .bedrock => "bedrock-converse-stream",
        };
    }

    fn read(ctx: *core.Context, file: S) !V {
        const a = ctx.allocator;
        const path = try std.fs.path.join(a, &.{ ctx.paths.home, file });
        const raw = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .null,
            else => return err,
        };
        return std.json.parseFromSliceLeaky(V, a, raw, .{});
    }

    fn publicBase(a: A, raw: S) !S {
        const uri = std.Uri.parse(raw) catch return "";
        if (uri.host == null or (!eq(uri.scheme, "https") and !eq(uri.scheme, "http"))) return "";
        // Exclude userinfo, query tokens and fragments.
        return a.print("{f}", .{uri.fmt(.{ .scheme = true, .authority = true, .path = !uri.path.isEmpty() })});
    }

    const Entry = struct {
        provider: S,
        request: ?S = null,
        remote: ?S = null,
    };
    const Payload = struct { models: []const Model, configuredProviders: []const S };
    const Mode = enum { open, refresh, compare, wait };
    entries: std.ArrayList(Entry) = .empty,
    scope: ?u64 = null,
    served: ?u64 = null,
    next_refresh_ms: i64 = 0,

    pub fn reset(self: *ModelCatalog) void {
        for (self.entries.items) |item| {
            heap.free(item.provider);
            if (item.request) |req| heap.free(req);
            if (item.remote) |data| heap.free(data);
        }
        self.entries.deinit(heap);
        self.* = .{};
    }

    fn providerEntry(self: *ModelCatalog, provider: S) !*Entry {
        for (self.entries.items) |*item| if (eq(item.provider, provider)) return item;
        try self.entries.ensureUnusedCapacity(heap, 1);
        self.entries.appendAssumeCapacity(.{ .provider = try heap.dupe(u8, provider) });
        return &self.entries.items[self.entries.items.len - 1];
    }

    fn pending(self: *ModelCatalog) bool {
        for (self.entries.items) |item| if (item.request != null) return true;
        return false;
    }

    fn digest(a: A, value: anytype) !u64 {
        return std.hash.Wyhash.hash(0, try core.stringify(a, value));
    }

    pub fn reload(self: *ModelCatalog, b: anytype) !void {
        const previous = self.served orelse return;
        const data = try self.snapshot(b, .refresh);
        self.served = try digest(b.ctx.allocator, data);
        if (previous != self.served.?) try messages.write(b.ctx, .{ .type = "model_catalog_changed" });
    }

    pub fn reply(self: *ModelCatalog, b: anytype, p: V) !void {
        const mode: Mode = if (core.boolean(p, "waitForRefresh")) .wait else if (core.boolean(p, "refresh")) .refresh else .open;
        const data = try self.snapshot(b, mode);
        if (mode != .wait) self.served = try digest(b.ctx.allocator, data);
        try b.send(data);
    }

    // pylond already runs discovery on worker threads. Keep the socket free
    // for normal commands and publish once the last provider has answered.
    pub fn receive(self: *ModelCatalog, b: anytype, p: V) !void {
        for (self.entries.items) |*item| {
            const req = item.request orelse continue;
            if (!eq(req, text(p, "request_id"))) continue;
            heap.free(req);
            item.request = null;
            if (text(p, "error").len == 0 and field(p, "models") == .array) {
                const data = try core.stringify(heap, p);
                if (item.remote) |old| heap.free(old);
                item.remote = data;
            }
            if (self.pending()) return;
            const before = self.served orelse return;
            const scope = self.scope;
            const data = self.snapshot(b, .compare) catch |err| switch (err) {
                error.OutOfMemory => return err,
                // A changed config can be invalid. Report it on the next open.
                else => return,
            };
            // A response from an earlier account must not announce a change
            // for the new one. snapshot() invalidates the cache on a switch.
            if (self.scope != scope) return;
            const after = try digest(b.ctx.allocator, data);
            self.served = after;
            if (before != after) try messages.write(b.ctx, .{ .type = "model_catalog_changed" });
            return;
        }
    }

    fn snapshot(self: *ModelCatalog, b: anytype, mode: Mode) !Payload {
        const ctx = b.ctx;
        const a = ctx.allocator;
        const active = b.session.?.model;
        const store = auth.Store{ .a = a, .io = ctx.io, .home = ctx.paths.home, .env = ctx.env };
        const saved = try store.state();
        const rows = try store.rows();
        const local = field(try read(ctx, "models.json"), "providers");
        const legacy = try read(ctx, "config.json");
        const overrides = if (legacy == .object) legacy.object.get("model_prices") else null;
        const session_key = if (b.launch.api_key) |key| key.len != 0 else false;
        // Changing accounts must invalidate both cached results and replies
        // still in flight. Never retain credentials in the catalog.
        const scope = try digest(a, .{ saved, rows, field(legacy, "api_key"), field(legacy, "base_url"), active.provider, active.baseUrl, b.launch.api_key });
        if (self.scope != scope) {
            self.reset();
            self.scope = scope;
        }
        const now = std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
        const refresh = !b.launch.offline and !self.pending() and
            (mode == .refresh or (mode == .open and now >= self.next_refresh_ms));

        var providers: std.ArrayList(S) = .empty;
        var models: std.ArrayList(Model) = .empty;
        for (rows) |row| {
            const current = eq(active.provider, row.id);
            const configured = row.status == .configured or row.refreshable or (current and session_key);
            if (configured) try providers.append(a, row.id);
            const definition = field(field(local, row.id), "models");
            const credential = saved.credentials.map.get(row.id);
            const from_config = eq(row.id, optional(text(legacy, "provider")) orelse "responses") and credential == null;
            const pinned = if (credential) |c| c.model else if (from_config) optional(text(legacy, "model")) else null;
            const raw_base = if (current)
                active.baseUrl
            else if (credential) |c|
                c.base_url
            else if (from_config and text(legacy, "base_url").len != 0)
                text(legacy, "base_url")
            else
                try store.defaultBase(row.provider);
            const base = try publicBase(a, raw_base);
            var ids: std.StringArrayHashMapUnmanaged(V) = .empty;
            const discover = configured or (current and !eq(raw_base, row.provider.defaults(null).base_url));
            var remote_data: V = .null;
            if (!b.launch.offline and discover) {
                const key = if (current) b.launch.api_key else null;
                if (mode == .wait and current) {
                    try b.conn.sendCommand(.{ .@"config.models.list" = .{ .request_id = "rpc-model-catalog", .provider = row.id, .api_key = key } });
                    remote_data = try b.wait("config.models.result");
                    if (!eq(text(remote_data, "request_id"), "rpc-model-catalog")) return b.fail("Mismatched model catalog response");
                    if (text(remote_data, "error").len != 0) return b.fail(text(remote_data, "error"));
                    if (field(remote_data, "models") != .array) return b.fail("Invalid daemon model catalog");
                } else if (mode != .wait) {
                    const item = try self.providerEntry(row.id);
                    if (refresh) {
                        const id = try a.print("catalog-refresh-{s}", .{try core.uuid(ctx)});
                        try b.conn.sendCommand(.{ .@"config.models.list" = .{ .request_id = id, .provider = row.id, .api_key = key } });
                        item.request = try heap.dupe(u8, id);
                    }
                    if (item.remote) |raw| remote_data = try std.json.parseFromSliceLeaky(V, a, raw, .{});
                }
            }
            const remote = field(remote_data, "models");
            const reported = field(remote_data, "reasoning_levels");
            if (remote == .array) for (remote.array.items) |id| {
                if (id == .string and id.string.len != 0) try ids.put(a, id.string, .null);
            };
            if (current) {
                if (active.id.len != 0) try ids.put(a, active.id, .null);
            } else if (pinned) |id| {
                if (id.len != 0) try ids.put(a, id, .null);
            }
            if (definition == .array) for (definition.array.items) |meta| {
                const id = text(meta, "id");
                if (id.len != 0) try ids.put(a, id, meta);
            };
            for (ids.keys(), ids.values()) |id, meta| {
                var model = Model{ .id = id, .name = id, .provider = row.id, .api = if (current) active.api else api(row.provider), .baseUrl = base };
                const cfg = .{ .provider = row.provider, .base_url = raw_base, .model = id };
                try model.describe(a, meta, field(reported, id), cfg, overrides);
                try models.append(a, model);
            }
        }
        std.mem.sort(Model, models.items, {}, Model.less);
        std.mem.sort(S, providers.items, {}, struct {
            fn less(_: void, left: S, right: S) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.less);
        if (refresh) self.next_refresh_ms = now + 60 * 60 * 1000;
        return .{ .models = models.items, .configuredProviders = providers.items };
    }
};
