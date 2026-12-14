//! RLM requests which operate on independent daemon roots or the model catalog.
const std = @import("std");
const Session = @import("../../session/session.zig").Session;
const models = @import("../../llm/models.zig");
const launch = @import("../../../core/protocol/launch.zig");
const frames = @import("../../../core/protocol/frames.zig");
const S = []const u8;
const Allocator = std.mem.Allocator;

pub fn create(s: *Session, path: S, args: std.json.ObjectMap) anyerror![]u8 {
    const rt = s.rt;
    if (s.parent != null or s.factory_cli or rt.paths.temporary_state != null) return error.ResidentRootRequired;
    const prompt = frames.getStringField(args, "prompt") orelse return error.MissingArgument;
    if (std.mem.trim(u8, prompt, " \n\r\t").len == 0) return error.EmptyPrompt;
    const name = try @import("../../session/actions.zig").validateTitle(frames.getStringField(args, "name") orelse "New session");
    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var opts = s.launchOptions() orelse launch.Options{};
    var settings = try s.llmSnapshot();
    defer settings.deinit(rt.allocator);
    const provider = settings.providerId();
    if (frames.getStringField(args, "model")) |raw| {
        const prefix = try a.print("{s}/", .{provider});
        const id = if (std.mem.startsWith(u8, raw, prefix)) raw[prefix.len..] else raw;
        if (id.len == 0) return error.MissingModel;
        opts.model = id;
    }
    if (frames.getStringField(args, "thinking")) |value| opts.thinking = launch.thinkingLevel(value) orelse return error.InvalidReasoningEffort;
    var dir = try std.Io.Dir.openDirAbsolute(rt.io, path, .{});
    dir.close(rt.io);
    const workspace = try rt.workspace(path);
    var bytes: [12]u8 = undefined;
    rt.io.random(&bytes);
    const sid = try a.print("sess-{s}", .{std.fmt.bytesToHex(bytes, .lower)});
    const target = try rt.sessions.create(workspace, sid, name, s.policy().getMode());
    try target.applyLaunch(opts);
    if (frames.getStringField(args, "name") != null) try target.rename(name);
    const file = try rt.store.rootFile(sid);
    defer rt.allocator.free(file);
    const response = try std.json.Stringify.valueAlloc(rt.allocator, .{
        .session_id = sid,
        .active_session_id = sid,
        .name = name,
        .session_file = file,
        .model = opts.model orelse settings.model,
    }, .{});
    errdefer rt.allocator.free(response);
    if (!target.tryBeginPrompt(true)) return error.SessionBusy;
    errdefer target.end();
    const owned = try target.allocator.dupe(u8, prompt);
    errdefer target.allocator.free(owned);
    // An agent-provided prompt is always text, even if it starts with '!'.
    try rt.tasks.spawn(@import("../loop.zig").runTurnThread, .{ target, owned, null, true, null, false, null });
    return response;
}

const Model = struct { provider: S, id: S, name: S, selector: S };
const Match = struct {
    model: Model,
    score: usize,

    fn less(_: void, lhs: Match, rhs: Match) bool {
        if (lhs.score != rhs.score) return lhs.score < rhs.score;
        return std.mem.order(u8, lhs.model.selector, rhs.model.selector) == .lt;
    }
};

fn normalize(a: Allocator, raw: S) !S {
    const buf = try a.alloc(u8, raw.len);
    var n: usize = 0;
    for (raw) |c| {
        if (!std.ascii.isAlphanumeric(c)) continue;
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    return buf[0..n];
}

fn search(a: Allocator, provider: S, ids: []const S, query: S, limit: usize) ![]Model {
    const q = try normalize(a, query);
    var matches: std.ArrayList(Match) = .empty;
    for (ids) |id| {
        const selector = try a.print("{s}/{s}", .{ provider, id });
        var score: usize = if (q.len == 0) 0 else 9;
        if (q.len != 0) {
            for ([_]S{ selector, id }, 0..) |raw, i| {
                const field = try normalize(a, raw);
                const offset = std.mem.indexOf(u8, field, q) orelse continue;
                const rank: usize = if (field.len == q.len) 0 else if (offset == 0) 3 else 6;
                score = @min(score, rank + i);
            }
        }
        if (score == 9) continue;
        try matches.append(a, .{ .model = .{ .provider = provider, .id = id, .name = id, .selector = selector }, .score = score });
    }
    std.mem.sort(Match, matches.items, {}, Match.less);
    const out = try a.alloc(Model, @min(limit, matches.items.len));
    for (out, 0..) |*row, i| row.* = matches.items[i].model;
    return out;
}

pub fn findModels(s: *Session, query: S, limit: i64) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var settings = try s.llmSnapshot();
    defer settings.deinit(s.allocator);
    const local = [_]S{settings.model};
    const offline = if (s.launchOptions()) |opt| opt.offline else false;
    const ids = if (offline) &local else (try models.list(a, s.rt.io, models.Endpoint.select(settings.config(), null, null))).ids;
    const rows = try search(a, settings.providerId(), ids, query, @intCast(std.math.clamp(limit, 1, 20)));
    return std.json.Stringify.valueAlloc(s.allocator, .{ .models = rows }, .{});
}

test "catalog search normalizes, ranks and limits results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try search(arena.allocator(), "responses", &.{ "z/gpt", "GPT-fast", "unrelated", "GPT" }, "g.p-t", 2);
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expectEqualStrings("responses/GPT", rows[0].selector);
    try std.testing.expectEqualStrings("GPT-fast", rows[1].id);
}
