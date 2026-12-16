//! User-selected model routes. A route lasts for one model request and never
//! mutates session selection, workspace policy, or the active provider login.
const std = @import("std");
const llm = @import("../llm/responses.zig");
const budget = @import("context_budget.zig");
const Session = @import("../session/session.zig").Session;
const LlmSettings = @import("../runtime.zig").LlmSettings;
const j = @import("../../core/values.zig");
const A = std.mem.Allocator;
const V = j.Value;
const S = []const u8;
const eq = std.ascii.eqlIgnoreCase;
const trim = @import("../../core/text.zig").trim;

fn read(a: A, io: std.Io, home: S, name: S) !V {
    const path = try std.fs.path.join(a, &.{ home, name });
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return .null,
        else => return err,
    };
    return std.json.parseFromSliceLeaky(V, a, raw, .{});
}

// These settings authorize sending conversation content to a paid model.
// Workspace files and models.json cannot set routes, endpoints or API keys.
const Settings = struct {
    image: S = "",
    auxiliary: S = "",
    allowed: V = .null,
    block_images: bool = false,

    fn apply(self: *Settings, doc: V) void {
        if (doc != .object) return;
        if (doc.object.contains("imageModel")) self.image = trim(j.text(doc, "imageModel"));
        if (doc.object.contains("auxiliaryModel")) self.auxiliary = trim(j.text(doc, "auxiliaryModel"));
        if (doc.object.get("allowedModels")) |value| self.allowed = value;
        const block = j.field(j.field(doc, "images"), "blockImages");
        if (block == .bool) self.block_images = block.bool;
    }

    fn load(a: A, s: *Session) !Settings {
        var settings: Settings = .{};
        for ([_]S{ "config.json", "settings.json" }) |name| {
            settings.apply(try read(a, s.rt.io, s.rt.paths.home_dir, name));
        }
        return settings;
    }
};

const Meta = struct {
    image: ?bool = null,
    window: u64 = 0,
    output: u64 = 0,
    reasoning: ?bool = null,
    levels: V = .null,

    fn parse(row: V) Meta {
        const inputs = j.field(row, "input");
        const reasoning = j.field(row, "reasoning");
        var meta: Meta = .{
            .window = @intCast(@max(0, j.integer(row, "contextWindow"))),
            .output = @intCast(@max(0, j.integer(row, "maxTokens"))),
            .reasoning = if (reasoning == .bool) reasoning.bool else null,
            .levels = j.field(row, "thinkingLevelMap"),
        };
        if (inputs == .array) {
            meta.image = false;
            for (inputs.array.items) |input| {
                if (input == .string and eq(input.string, "image")) meta.image = true;
            }
        }
        return meta;
    }
};

const Model = struct {
    provider: S,
    id: S,
    meta: Meta = .{},

    fn from(cfg: llm.Config) Model {
        return .{ .provider = cfg.profile orelse @tagName(cfg.provider), .id = cfg.model };
    }

    fn same(self: Model, other: Model) bool {
        return eq(self.provider, other.provider) and eq(self.id, other.id);
    }

    fn supportsImages(self: Model) ?bool {
        if (self.meta.image) |capable| return capable;
        // Family defaults from Prime's catalog.v1.json. User metadata takes
        // precedence for private deployments and text-only variants.
        const id = self.id;
        if (eq(id, "o3-mini") or eq(id, "gpt-4")) return false;
        for ([_]S{ "gpt-4o", "gpt-4.1", "gpt-4-turbo", "gpt-5", "gpt-6", "o3", "o4-mini", "claude-sonnet-", "claude-haiku-", "claude-opus-", "claude-fable-", "gemini-", "gemma-4-" }) |prefix| {
            if (std.ascii.startsWithIgnoreCase(id, prefix)) return true;
        }
        return null;
    }
};

fn providers(a: A, s: *Session) !V {
    return j.field(try read(a, s.rt.io, s.rt.paths.home_dir, "models.json"), "providers");
}

// A slash in the model id is preserved after the provider. Bare ids must be
// unambiguous in the user catalog, otherwise they use the session provider.
fn resolve(catalog: V, session_provider: S, reference: S) !Model {
    const slash = std.mem.indexOfScalar(u8, reference, '/');
    const provider = if (slash) |at| trim(reference[0..at]) else session_provider;
    const id = if (slash) |at| trim(reference[at + 1 ..]) else reference;
    if (provider.len == 0 or id.len == 0) return error.InvalidModelSelector;
    var match: ?Model = null;
    if (catalog == .object) {
        for (catalog.object.keys(), catalog.object.values()) |name, entry| {
            if (slash != null and !eq(name, provider)) continue;
            const models = j.field(entry, "models");
            if (models != .array) continue;
            for (models.array.items) |row| {
                const model_id = j.text(row, "id");
                if (!eq(id, model_id)) continue;
                if (match != null) return error.AmbiguousModel;
                match = .{ .provider = name, .id = model_id, .meta = Meta.parse(row) };
            }
        }
    }
    if (match) |model| return model;
    // Pylon also supports providers with no local catalog. Their explicitly
    // configured model id is sent verbatim, with wire errors surfaced as-is.
    return .{ .provider = provider, .id = id };
}

fn current(a: A, catalog: V, cfg: llm.Config) !Model {
    const model = Model.from(cfg);
    return resolve(catalog, model.provider, try a.print("{s}/{s}", .{ model.provider, model.id }));
}

extern "c" fn fnmatch(pattern: [*:0]const u8, string: [*:0]const u8, flags: c_int) c_int;

fn allowed(a: A, list: V, target: Model) !bool {
    if (list == .null) return true;
    if (list != .array) return false;
    const full = try a.print("{s}/{s}", .{ target.provider, target.id });
    if (std.mem.indexOfScalar(u8, full, 0) != null) return false;
    const selector = try a.dupeSentinel(u8, try std.ascii.allocLowerString(a, full), 0);
    const bare = selector[target.provider.len + 1 ..];
    for (list.array.items) |entry| {
        if (entry != .string or std.mem.indexOfScalar(u8, entry.string, 0) != null) continue;
        const pattern = try a.dupeSentinel(u8, try std.ascii.allocLowerString(a, trim(entry.string)), 0);
        if (fnmatch(pattern, selector, 0) == 0 or fnmatch(pattern, bare, 0) == 0) return true;
    }
    return false;
}

fn clampEffort(meta: Meta, requested: S) S {
    if (meta.reasoning == false) return "default";
    if (meta.levels != .object or eq(requested, "default")) return requested;
    const order = [_]S{ "none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra" };
    var lower: ?S = null;
    var reached = false;
    for (order) |level| {
        if (eq(level, requested)) reached = true;
        if (j.field(meta.levels, if (eq(level, "none")) "off" else level) != .string) continue;
        if (reached) return level;
        lower = level;
    }
    return lower orelse "default";
}

fn clampTier(cfg: llm.Config, requested: llm.ServiceTier) llm.ServiceTier {
    if (!cfg.provider.supportsTier()) return .auto;
    if (requested == .auto or requested == .default) return requested;
    if (cfg.provider == .chat_completions and eq(cfg.profile orelse "", "openrouter")) return requested;
    if (cfg.provider == .responses and !(cfg.oauth and requested == .flex)) {
        const id = cfg.model;
        if (eq(id, "gpt-5.4") or eq(id, "gpt-5.5") or eq(id, "gpt-5.6") or eq(id, "gpt-6-astra") or
            std.mem.startsWith(u8, id, "gpt-5.6-")) return requested;
    }
    return .default;
}

pub const Route = struct {
    cfg: llm.Config,
    owned: ?LlmSettings = null,
    routed: bool = false,
    omit_images: bool = false,
    block: bool = false,
    meta: Meta = .{},

    pub fn deinit(self: *Route, a: A) void {
        if (self.owned) |*settings| settings.deinit(a);
    }

    pub fn capacity(self: Route, s: *Session) u64 {
        const limits = budget.limits(self.cfg, s.rt.paths.environ_map);
        const window = if (self.meta.window == 0) limits.window else @min(self.meta.window, limits.window);
        const output = if (self.meta.output == 0) limits.output else @min(self.meta.output, limits.output);
        return window -| output;
    }

    fn select(a: A, s: *Session, cfg: llm.Config, settings: Settings, target: Model) !Route {
        if (!try allowed(a, settings.allowed, target)) return error.ModelNotAllowed;
        var route: Route = .{ .cfg = cfg, .routed = true, .meta = target.meta, .block = settings.block_images };
        errdefer route.deinit(s.allocator);
        if (!eq(target.provider, Model.from(cfg).provider)) {
            // A child pinned to a provider must not silently acquire a
            // different credential. Never carry --api-key across providers.
            if (s.child_provider != null) return error.PinnedProvider;
            const opts = s.launchOptions() orelse @import("../../core/protocol/launch.zig").Options{};
            route.owned = try s.rt.providerSettings(.{ .provider = target.provider, .model = target.id, .offline = opts.offline }, true);
            route.cfg = route.owned.?.config();
        }
        if (!route.cfg.hasCredential()) return error.MissingModelCredential;
        route.cfg.model = target.id;
        route.cfg.auto_retry = cfg.auto_retry;
        route.cfg.reasoning_effort = clampEffort(target.meta, cfg.reasoning_effort);
        route.cfg.tier = clampTier(route.cfg, cfg.tier);
        route.omit_images = target.supportsImages() == false;
        return route;
    }

    fn announce(self: Route, a: A, s: *Session, purpose: S) !void {
        const text = try a.print("{s} uses {s}/{s} for this request. Session selection is unchanged.", .{
            purpose, Model.from(self.cfg).provider, self.cfg.model,
        });
        s.emitEvent(.{ .@"system.notice" = .{ .text = text } }, true);
    }
};

fn includesImage(item: S) bool {
    return std.mem.indexOf(u8, item, "\"type\":\"input_image\"") != null;
}

fn hasMedia(items: []const S) bool {
    for (items) |item| {
        if (includesImage(item) or std.mem.indexOf(u8, item, "\"type\":\"input_video\"") != null) return true;
    }
    return false;
}

/// The caller creates a fresh batch for every admitted turn. Retain the
/// decision across tool steps, steering and compaction within that turn.
pub const Batch = struct {
    images: bool = false,
    announced: bool = false,

    pub fn begin(items: []const S) Batch {
        if (items.len == 0) return .{};
        const prompt = items[items.len - 1];
        return .{ .images = std.mem.startsWith(u8, prompt, "{\"role\":\"user\"") and includesImage(prompt) };
    }

    pub fn toolOutput(self: *Batch, item: S) void {
        self.images = self.images or includesImage(item);
    }

    /// A mid-turn steer can append a new user item with an attachment. That
    /// image belongs to this turn, so routing must see it even though the
    /// turn started with a text-only prompt.
    pub fn syncHistory(self: *Batch, items: []const S) void {
        if (self.images or items.len == 0) return;
        const last = items[items.len - 1];
        if (std.mem.startsWith(u8, last, "{\"role\":\"user\"") and includesImage(last)) self.images = true;
    }

    pub fn forStep(self: *Batch, a: A, s: *Session, cfg: llm.Config) !Route {
        self.syncHistory(s.historyItems());
        const unchanged: Route = .{ .cfg = cfg };
        if (!self.images and !hasMedia(s.historyItems())) return unchanged;
        const settings = try Settings.load(a, s);
        if (settings.block_images) {
            if (self.images and !self.announced) {
                s.emitEvent(.{ .@"system.notice" = .{ .text = "Attachments omitted by images.blockImages." } }, true);
                self.announced = true;
            }
            return .{ .cfg = cfg, .block = true };
        }
        if (settings.image.len == 0) return unchanged;
        const catalog = try providers(a, s);
        const session = try current(a, catalog, cfg);
        if (session.supportsImages() == true) return unchanged;
        // Previous images must not silently keep a future text-only turn on
        // the more expensive model, or reach the text-only session model.
        if (!self.images) return .{ .cfg = cfg, .omit_images = true };
        const target = try resolve(catalog, session.provider, settings.image);
        if (target.supportsImages() == false) return error.ModelRejectsImages;
        if (target.same(session)) return unchanged;
        var route = try Route.select(a, s, cfg, settings, target);
        errdefer route.deinit(s.allocator);
        if (!self.announced) try route.announce(a, s, "imageModel");
        self.announced = true;
        return route;
    }
};

pub fn forSummary(a: A, s: *Session, cfg: llm.Config, default_helper: llm.Config, required: u64) !Route {
    const settings = try Settings.load(a, s);
    var fallback: Route = .{ .cfg = if (settings.auxiliary.len == 0) default_helper else cfg, .block = settings.block_images };
    if (settings.image.len == 0 and settings.auxiliary.len == 0) return fallback;
    const catalog = try providers(a, s);
    const session = try current(a, catalog, fallback.cfg);
    fallback.omit_images = session.supportsImages() == false or (settings.image.len != 0 and session.supportsImages() == null);
    if (settings.auxiliary.len == 0) return fallback;
    const target = resolve(catalog, session.provider, settings.auxiliary) catch |err| return warn(s, a, fallback, err);
    if (target.same(session)) return fallback;
    var route = Route.select(a, s, cfg, settings, target) catch |err| return warn(s, a, fallback, err);
    errdefer route.deinit(s.allocator);
    if (required > route.capacity(s)) {
        route.deinit(s.allocator);
        return warn(s, a, fallback, error.ContextWindowTooSmall);
    }
    try route.announce(a, s, "auxiliaryModel");
    return route;
}

fn warn(s: *Session, a: A, fallback: Route, err: anyerror) !Route {
    const message = try a.print("auxiliaryModel unavailable ({s}). Using the session model for compaction.", .{@errorName(err)});
    s.emitEvent(.{ .@"system.notice" = .{ .text = message } }, true);
    return fallback;
}

test "model routing uses exact ids and explicit metadata with unambiguous bare selectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = try std.json.parseFromSliceLeaky(V, a,
        \\{"responses":{"models":[{"id":"gpt-4o","input":["text"]},{"id":"group/id","input":["text","image"],"reasoning":false},{"id":"shared"}]},
        \\"team":{"models":[{"id":"shared"},{"id":"Vision","input":["image"],"contextWindow":333,"maxTokens":123,"thinkingLevelMap":{"medium":"medium","high":null}}]}}
    , .{});
    try std.testing.expectError(error.AmbiguousModel, resolve(catalog, "team", "shared"));
    try std.testing.expectError(error.InvalidModelSelector, resolve(catalog, "team", "team/"));
    try std.testing.expectEqual(false, (try resolve(catalog, "team", "responses/gpt-4o")).supportsImages().?);
    const vision = try resolve(catalog, "responses", "vision");
    try std.testing.expectEqualStrings("team", vision.provider);
    try std.testing.expectEqualStrings("Vision", vision.id);
    try std.testing.expectEqual(true, vision.supportsImages().?);
    try std.testing.expectEqual(333, vision.meta.window);
    try std.testing.expectEqual(123, vision.meta.output);
    try std.testing.expectEqualStrings("medium", clampEffort(vision.meta, "xhigh"));
    try std.testing.expectEqualStrings("medium", clampEffort(vision.meta, "minimal"));
    const grouped = try resolve(catalog, "team", "responses/group/id");
    try std.testing.expectEqualStrings("group/id", grouped.id);
    try std.testing.expectEqualStrings("default", clampEffort(grouped.meta, "high"));
}

test "model routing permission patterns match the full selector and bare id case insensitively" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const model: Model = .{ .provider = "team", .id = "family/vision" };
    for ([_]S{ "[\"TEAM/*\"]", "[\"family/vi?ion\"]", "[\"team/family/[vV]ision\"]", "[\"family/vision\"]" }) |raw|
        try std.testing.expect(try allowed(a, try std.json.parseFromSliceLeaky(V, a, raw, .{}), model));
    for ([_]S{ "[]", "[\"vision\"]", "[\"other/*\"]", "true" }) |raw|
        try std.testing.expect(!try allowed(a, try std.json.parseFromSliceLeaky(V, a, raw, .{}), model));
}

test "model routing image choice persists across tools but resets for a fresh batch" {
    try std.testing.expect(!Batch.begin(&.{"{\"role\":\"user\",\"content\":\"input_image\"}"}).images);
    const image = "{\"role\":\"user\",\"content\":[{\"type\":\"input_image\"}]}";
    var first = Batch.begin(&.{image});
    try std.testing.expect(first.images);
    first.toolOutput("{\"type\":\"function_call_output\"}");
    try std.testing.expect(first.images);
    var second = Batch.begin(&.{ image, "{\"role\":\"user\",\"content\":\"follow-up\"}" });
    try std.testing.expect(!second.images);
    second.toolOutput("{\"type\":\"function_call_output\",\"output\":[{\"type\":\"input_image\"}]}");
    try std.testing.expect(second.images);
}
