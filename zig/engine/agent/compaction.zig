//! Generate a context summary and reinject recently invoked skills.
const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const session_mod = @import("../session/session.zig");
const Session = session_mod.Session;
const spans = @import("../session/spans.zig");
const Span = spans.Span;
const budget = @import("context_budget.zig");
const native = @import("native_compact.zig");
const llm = @import("../llm/responses.zig");
const Allocator = std.mem.Allocator;
const model_io = @import("model_io.zig");
const skills_mod = @import("../extensibility/harness/skills.zig");
const hooks_mod = @import("../extensibility/hooks/hooks.zig");
const MAX_SKILL_REINJECT_EACH = 20 * 1024;
const MAX_SKILL_REINJECT_TOTAL = 60 * 1024;

const COMPACT_INSTRUCTIONS =
    \\You compress coding-agent conversations. Start with a concise "## Active Constraints & User Corrections" section listing every standing user constraint, prohibition, preference, and correction (carry forward prior ones unchanged unless superseded).
    \\Then summarize goals, decisions made, files inspected or changed (with paths), important findings, Python REPL variables that hold useful state, open problems, and next steps.
    \\Note that pre-compaction details remain searchable via `harness.search_history(query)` in `python_repl`. Do not call tools. Output only the summary.
;

/// Appends a model-written summary as a `compaction` entry; the history then
/// starts over from it, re-injecting recently invoked still-visible skills.
pub fn kernelCall(s: *Session, cmd: []const u8, p: std.json.ObjectMap) ![]u8 {
    const a = s.allocator;
    const json = std.json.Stringify.valueAlloc;
    if (std.mem.eql(u8, cmd, "compact.run")) {
        if (s.historyItems().len == 0) return json(a, .{ .scheduled = false, .reason = "Nothing to compact yet" }, .{});
        const focus = frames.getStringField(p, "instructions") orelse "";
        s.mutex.lockUncancelable(s.rt.io);
        defer s.mutex.unlock(s.rt.io);
        if (s.turn.compact_focus == null) s.turn.compact_focus = try a.dupe(u8, focus);
        return json(a, .{ .scheduled = true }, .{});
    }
    var settings = try s.llmSnapshot();
    defer settings.deinit(a);
    const model = try s.effectiveModelDup(a, settings.model);
    defer a.free(model);
    var cfg = settings.config();
    cfg.model = model;
    const window = budget.limits(cfg, s.rt.paths.environ_map).window;
    const tokens = if (s.context.measurement) |m| m.tokens else null;
    const percent: ?f64 = if (tokens) |n| @as(f64, @floatFromInt(n)) * 100 / @as(f64, @floatFromInt(window)) else null;
    s.mutex.lockUncancelable(s.rt.io);
    defer s.mutex.unlock(s.rt.io);
    return json(a, .{ .tokens = tokens, .context_window = window, .percent = percent, .scheduled = s.turn.compact_focus != null }, .{});
}

/// Drain only after the foreground batch has recorded every paired tool result.
pub fn finishBatch(s: *Session, turn_id: spans.Id, success: bool) void {
    s.mutex.lockUncancelable(s.rt.io);
    const pending = s.turn.compact_focus;
    s.turn.compact_focus = null;
    s.mutex.unlock(s.rt.io);
    const focus = pending orelse return;
    defer s.allocator.free(focus);
    if (!success or s.isCancelled()) return;
    compact(s, .{ .manual = focus }, turn_id, true) catch |err| {
        if (!s.isCancelled()) s.emitError("Requested compaction failed: {s}", .{@errorName(err)});
    };
}

/// Caller holds the turn.
pub fn compactHistory(s: *Session, trigger: session_mod.CompactionTrigger, turn_id: spans.Id) !void {
    return compact(s, trigger, turn_id, trigger == .automatic);
}

fn compact(s: *Session, trigger: session_mod.CompactionTrigger, turn_id: spans.Id, keep_recent: bool) !void {
    const previous_phase = s.turn.phase.swap(.compacting, .acq_rel);
    defer s.turn.phase.store(previous_phase, .release);
    const a = s.allocator;
    const history = s.historyItems();
    if (history.len == 0) return;

    var settings = try s.llmSnapshot();
    defer settings.deinit(a);
    const override = try s.modelOverrideDup(a);
    defer if (override) |model| a.free(model);
    var cfg = settings.config();
    if (override) |model| cfg.model = model;
    const env = s.rt.paths.environ_map;
    const limits = budget.limits(cfg, env);
    const estimated = try budget.estimatedTokens(s, cfg);
    // Manual /compact deliberately resets to one summary. Automatic
    // compaction keeps the active request and recent complete tool steps.
    const split = if (keep_recent)
        try retainFrom(a, history, @min(16_384, limits.threshold / 4))
    else
        history.len;
    const prefix = history[0..split];
    var tail: std.ArrayList([]const u8) = .empty;
    defer tail.deinit(a);
    var retained_users: usize = 0;
    for (history[split..]) |item| {
        if (try session_mod.extractRealUserMessage(a, item)) |user| {
            a.free(user);
            retained_users += 1;
        }
        // Skill bodies are filtered for current visibility and reinjected below.
        if (std.mem.indexOf(u8, item, "\"content\":\"<skill ") == null) try tail.append(a, item);
    }

    const rules = try s.copySkillVisibility(a);
    defer skills_mod.freeVisibilityRules(a, rules);
    var disc = s.harness().discoverSkills(rules) catch skills_mod.DiscoveryResult{};
    defer disc.deinit(a);

    // Collect invoked skills (most-recent first), filtering to currently valid & model-visible.
    var seen_names: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = seen_names.keyIterator();
        while (it.next()) |k| a.free(k.*);
        seen_names.deinit(a);
    }
    var reinject: std.ArrayList([]u8) = .empty;
    defer {
        for (reinject.items) |m| a.free(m);
        reinject.deinit(a);
    }
    var omitted: std.ArrayList([]u8) = .empty;
    defer {
        for (omitted.items) |n| a.free(n);
        omitted.deinit(a);
    }

    var total_reinject_bytes: usize = 0;
    var i = history.len;
    while (i > 0) : (i -= 1) {
        const item_json = history[i - 1];
        if (std.mem.indexOf(u8, item_json, "\"role\":\"user\"") == null) continue;
        var p = std.json.parseFromSlice(std.json.Value, a, item_json, .{}) catch continue;
        defer p.deinit();
        if (p.value != .object) continue;
        const c = frames.getStringField(p.value.object, "content") orelse continue;
        const sm = session_mod.parseSkillMessage(c) orelse continue;
        if (seen_names.contains(sm.name)) continue;
        try seen_names.put(a, try a.dupe(u8, sm.name), {});

        const sk = disc.findActive(sm.name) orelse continue;
        if (!sk.valid or !sk.visibility.modelVisible()) continue;

        const body_slice = if (sm.body.len > MAX_SKILL_REINJECT_EACH)
            skills_mod.utf8Prefix(sm.body, MAX_SKILL_REINJECT_EACH)
        else
            sm.body;
        const trunc_note = if (sm.body.len > MAX_SKILL_REINJECT_EACH) "\n...(truncated)" else "";
        const msg = try std.fmt.allocPrint(a, "<skill name=\"{s}\" source=\"{s}\" dir=\"{s}\">\n{s}{s}\n</skill>", .{
            sk.name,
            sk.source.toString(),
            sk.dir,
            body_slice,
            trunc_note,
        });
        if (total_reinject_bytes + msg.len <= @min(MAX_SKILL_REINJECT_TOTAL, limits.threshold / 2)) {
            total_reinject_bytes += msg.len;
            try reinject.append(a, msg);
        } else {
            a.free(msg);
            try omitted.append(a, try a.dupe(u8, sm.name));
        }
    }

    const focus = switch (trigger) {
        .automatic => "",
        .manual => |text| text,
    };
    const trigger_str = switch (trigger) {
        .automatic => "auto",
        .manual => "manual",
    };

    const precompact_extra = preCompactHook(s, trigger_str, focus) catch null;
    defer if (precompact_extra) |extra| a.free(extra);

    const base_req = if (focus.len == 0) "Summarize the conversation above for your own continuation." else focus;
    const req_text = if (precompact_extra) |pe|
        try std.fmt.allocPrint(a, "{s}\n\n{s}", .{ base_req, pe })
    else
        try a.dupe(u8, base_req);
    defer a.free(req_text);

    const request = try model_io.messageItem(a, "user", req_text);
    defer a.free(request);
    var helper = cfg;
    if (override == null and settings.subagent_model.len > 0) helper.model = settings.subagent_model;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var required = budget.itemTokens(request) + budget.itemTokens(COMPACT_INSTRUCTIONS);
    for (prefix) |item| {
        if (!llm.isNativeHistory(item)) required +|= budget.itemTokens(item);
    }
    var route = try @import("model_routing.zig").forSummary(aa, s, cfg, helper, required);
    defer route.deinit(a);
    const items = try summaryInput(aa, prefix, request, route.capacity(s), route.cfg.provider);
    const semantic = @import("semantic_edges.zig");
    var summary_request = semantic.request(s, true);
    var native_request = semantic.request(s, true);
    var result = try model_io.completeWithRoute(s, route, COMPACT_INSTRUCTIONS, items, turn_id, "Summarize context", &summary_request);
    defer result.deinit(a);
    const summary = result.text;
    if (std.mem.trim(u8, summary, " \r\n\t").len == 0) return error.EmptySummary;

    var final_summary_w: std.Io.Writer.Allocating = .init(a);
    defer final_summary_w.deinit();
    try final_summary_w.writer.writeAll(summary);
    // Rebuild excerpts from the real branch every time, never recursively
    // quote a previous synthetic summary or introduce duplicate user turns.
    const users = s.context.user_messages.items;
    try userExcerpts(&final_summary_w.writer, users[0..users.len -| retained_users], @min(8192, limits.threshold / 4));
    if (omitted.items.len > 0) {
        try final_summary_w.writer.writeAll("\n\nPreviously invoked skills omitted from this reload: ");
        var idx = omitted.items.len;
        while (idx > 0) : (idx -= 1) {
            if (idx < omitted.items.len) try final_summary_w.writer.writeAll(", ");
            try final_summary_w.writer.writeAll(omitted.items[idx - 1]);
        }
        try final_summary_w.writer.writeAll(". Invoke them again if needed.");
    }

    if (s.isCancelled()) return error.Cancelled;
    // A routed summary avoids a second paid call on the session model.
    const wrapper = if (!route.routed and native.enabled(cfg, env)) blk: {
        const instructions = try std.mem.concat(aa, u8, &.{ COMPACT_INSTRUCTIONS, "\n", req_text });
        const projected = try model_io.projectMedia(aa, route, prefix);
        break :blk native.compact(s, cfg, projected, instructions, turn_id, &native_request) catch |err| {
            if (s.isCancelled()) return error.Cancelled;
            const notice = try std.fmt.allocPrint(aa, "Native compaction failed ({s}). Continuing with the portable summary.", .{@errorName(err)});
            s.emitEvent(.{ .@"system.notice" = .{ .text = notice } }, true);
            break :blk null;
        };
    } else null;
    defer if (wrapper) |item| a.free(item);
    if (s.isCancelled()) return error.Cancelled;
    try s.context.appendCompactionWindow(s, final_summary_w.written(), trigger, result.input_tokens, result.output_tokens, .{
        .native = wrapper,
        .retained = tail.items,
        .estimated_tokens = estimated,
        .threshold_tokens = if (trigger == .automatic) limits.threshold else null,
    });

    semantic.finish(s, &summary_request);
    if (wrapper != null) semantic.finish(s, &native_request);
    var r_idx = reinject.items.len;
    while (r_idx > 0) : (r_idx -= 1) {
        const msg_item = try model_io.messageItem(a, "user", reinject.items[r_idx - 1]);
        defer a.free(msg_item);
        try s.appendHistory(msg_item);
    }
    @import("auto_refine.zig").arm(s);
}

fn preCompactHook(s: *Session, trigger: []const u8, focus: []const u8) !?[]u8 {
    const a = s.allocator;
    var payload: std.Io.Writer.Allocating = .init(a);
    defer payload.deinit();
    const w = &payload.writer;
    try w.writeAll("{\"hook_event_name\":\"PreCompact\",\"session_id\":");
    try frames.writeJsonString(w, s.id);
    try w.writeAll(",\"cwd\":");
    try frames.writeJsonString(w, s.workspace.path);
    try w.print(",\"trigger\":\"{s}\",\"custom_instructions\":", .{trigger});
    try hooks_mod.writeBoundedJsonString(w, focus, hooks_mod.MAX_FIELD_STRING_BYTES);
    try w.writeByte('}');
    var result = try hooks_mod.runEvent(a, s.rt.io, s.hookContext(&s.turn.shell_cancel), .PreCompact, trigger, &.{}, payload.written());
    defer result.deinit(a);
    s.emitHookRuns(.PreCompact, null, result.runs.items);
    return if (result.additional_context.len > 0) try a.dupe(u8, result.additional_context) else null;
}

/// Thread entry for `/compact`; caller holds `s.tryBegin()`.
pub fn compactThread(s: *Session, focus: []u8) void {
    defer s.allocator.free(focus);
    defer s.end();
    if (s.historyItems().len == 0) {
        s.emitEvent(.{ .@"system.notice" = .{ .text = "Nothing to compact yet." } }, false);
        return;
    }
    const turn = Span.begin(s, .Turn, null, "Compact", null);
    var status: spans.Status = .completed;
    defer turn.finish(status);
    compactHistory(s, .{ .manual = focus }, turn.id) catch |err| {
        status = spans.errorStatus(err);
        switch (err) {
            error.Cancelled => s.emitEvent(.{ .@"system.notice" = .{ .text = "Compaction interrupted." } }, false),
            error.ModelFailed => {},
            else => s.emitError("Compaction failed: {s}", .{@errorName(err)}),
        }
    };
}

const Items = []const []const u8;

fn field(a: Allocator, raw: []const u8, key: []const u8) ![]const u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    return frames.getStringField(v.object, key) orelse "";
}

fn isCall(item: []const u8) bool {
    return std.mem.startsWith(u8, item, "{\"type\":\"function_call\"");
}

fn isResult(item: []const u8) bool {
    return std.mem.startsWith(u8, item, "{\"type\":\"function_call_output\"");
}

fn isAssistant(item: []const u8) bool {
    return std.mem.startsWith(u8, item, "{\"role\":\"assistant\"");
}

/// The loop writes all parallel calls before their outputs in the same
/// order. Move boundaries over whole batches, including their native mirror.
fn retainFrom(allocator: Allocator, history: Items, max_tokens: u64) !usize {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var start = history.len;
    var i = start;
    var remaining = max_tokens;
    var batches: usize = 0;
    var trailing = true;
    while (i > 1 and batches < 2) {
        const end = i;
        const last = history[i - 1];
        const batch = isResult(last);
        if (batch) {
            while (i > 0 and isResult(history[i - 1])) i -= 1;
            const results = i;
            while (i > 0 and isCall(history[i - 1])) i -= 1;
            if (results - i != end - results) break;
            for (history[i..results], history[results..end]) |call, output| {
                const id = try field(a, call, "call_id");
                if (id.len == 0 or !std.mem.eql(u8, id, try field(a, output, "call_id"))) return start;
            }
            if (i > 0 and isAssistant(history[i - 1])) i -= 1;
            if (i > 0 and llm.isNativeHistory(history[i - 1])) i -= 1;
            batches += 1;
            trailing = false;
        } else {
            if (isCall(last) or llm.isNativeHistory(last) or
                std.mem.indexOf(u8, last, "\"content\":\"[Summary of the earlier conversation]") != null) break;
            i -= 1;
            if (isAssistant(last)) {
                trailing = false;
                if (i > 0 and llm.isNativeHistory(history[i - 1])) i -= 1;
            }
        }
        if (i == 0) break;
        for (history[i..end]) |item| {
            const cost = budget.itemTokens(item);
            if (cost > remaining) return start;
            remaining -= cost;
        }
        if (batch or trailing) start = i;
    }
    return start;
}

/// Oversized histories (including a switch to a smaller helper) cannot be
/// sent back unchanged. Quote a bounded transcript so clipping never sends a
/// partial tool exchange to the API. The full original remains searchable.
fn summaryInput(a: Allocator, prefix: Items, request: []const u8, usable: u64, provider: llm.Provider) !Items {
    var portable: std.ArrayList([]const u8) = .empty;
    var tokens: u64 = budget.itemTokens(request) + budget.itemTokens(COMPACT_INSTRUCTIONS);
    for (prefix) |item| {
        if (llm.isNativeHistory(item)) {
            // Gemini checks call signatures even in a tools-disabled summary.
            // The adapter verifies the source model, profile and endpoint.
            if (provider == .google and @import("../llm/google.zig").isNativeHistory(item)) try portable.append(a, item);
            continue;
        }
        tokens += budget.itemTokens(item);
        try portable.append(a, item);
    }
    if (tokens > usable) {
        var text: std.Io.Writer.Allocating = .init(a);
        for (portable.items) |item| {
            if (llm.isNativeHistory(item)) continue;
            if (std.mem.indexOf(u8, item, "\"image_url\":") != null or std.mem.indexOf(u8, item, "\"video_url\":") != null) {
                const caption = try session_mod.extractRealUserMessage(a, item) orelse "";
                try text.writer.print("[media omitted] {s}\n", .{caption});
            } else try text.writer.print("{s}\n", .{item});
        }
        var excerpt: std.Io.Writer.Allocating = .init(a);
        try excerpt.writer.writeAll("Transcript excerpts (oversized history):\n");
        const available = usable -| (budget.itemTokens(request) + budget.itemTokens(COMPACT_INSTRUCTIONS) + 64);
        try writeExcerpt(&excerpt.writer, text.written(), @intCast(available));
        portable.clearRetainingCapacity();
        try portable.append(a, try model_io.messageItem(a, "user", excerpt.written()));
    }
    try portable.append(a, request);
    return portable.items;
}

fn writeExcerpt(w: *std.Io.Writer, text: []const u8, max: usize) !void {
    if (text.len <= max) return w.writeAll(text);
    const head = skills_mod.utf8Prefix(text, max / 2);
    var i = text.len - max / 2;
    while (i < text.len and text[i] & 0xc0 == 0x80) i += 1;
    try w.print("{s}\n[...omitted...]\n{s}", .{ head, text[i..] });
}

/// Preserve the original task and latest corrections even if a summarizer
/// forgets them. Older requests are evidence, not commands to repeat.
fn userExcerpts(w: *std.Io.Writer, users: Items, max: usize) !void {
    if (users.len == 0 or max == 0) return;
    try w.writeAll("\n\nUser excerpts in order (respect later corrections, do not repeat completed tasks):\n");
    const first = if (users.len == 1) max else max / 2;
    try writeExcerpt(w, users[0], first);
    var remaining = max - @min(first, users[0].len);
    var i = users.len;
    while (i > 1 and users[i - 1].len + 1 <= remaining) {
        i -= 1;
        remaining -= users[i].len + 1;
    }
    if (i > 1 and remaining > 0) {
        try w.writeByte('\n');
        try writeExcerpt(w, users[i - 1], remaining);
    }
    for (users[i..]) |msg| try w.print("\n{s}", .{msg});
}

test "context budget retains parallel calls atomically with a trailing request" {
    const a = std.testing.allocator;
    const items = [_][]const u8{
        \\{"role":"user","content":"first"}
        ,
        \\{"type":"function_call","call_id":"a"}
        ,
        \\{"type":"function_call","call_id":"b"}
        ,
        \\{"type":"function_call_output","call_id":"a","output":"one"}
        ,
        \\{"type":"function_call_output","call_id":"b","output":"two"}
        ,
        \\{"role":"user","content":"latest"}
        ,
    };
    try std.testing.expectEqual(1, try retainFrom(a, &items, 1000));
    try std.testing.expectEqual(5, try retainFrom(a, &items, 45));
    try std.testing.expectEqual(4, try retainFrom(a, items[0..4], 1000));
    try std.testing.expectEqual(6, try retainFrom(a, &items, 1));
}

test {
    _ = budget;
    _ = native;
    _ = @import("auto_refine.zig");
}

test "context budget manual compact reload restores one summary, with no duplicate real users" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    var rt: @import("../runtime.zig").Runtime = undefined;
    try @import("../composition.zig").init(&rt, a, io, .{ .home_dir = path, .workspace = path, .python_script = "" }, .{ .base_url = "mock", .api_key = "", .model = "m" });
    defer rt.deinit();
    const s = try rt.sessions.create(try rt.workspace(path), "compact-reload", "", .ask);
    const first =
        \\{"role":"user","content":"Keep the API stable"}
    ;
    const live =
        \\{"role":"user","content":"continue"}
    ;
    const wrapper =
        \\{"type":"pylon_responses_content","compaction":true,"items":[{"type":"compaction","encrypted_content":"opaque"}],"model":"m","base_url":"mock"}
    ;
    try s.appendHistory(first);
    try s.appendHistory(live);
    try s.context.appendCompactionWindow(s, "automatic", .{ .automatic = 100 }, 5, 2, .{ .native = wrapper, .retained = &.{live} });
    const reopened = try Session.open(&rt, s.event_log.journal.path, null);
    defer reopened.destroy();
    try std.testing.expectEqual(3, reopened.historyItems().len);
    try std.testing.expectEqualStrings(wrapper, reopened.historyItems()[0]);
    try std.testing.expectEqualStrings(live, reopened.historyItems()[2]);
    try std.testing.expectEqual(s.historyBytes(), reopened.historyBytes());
    try std.testing.expectEqual(2, reopened.context.user_messages.items.len);
    try reopened.context.appendCompactionWindow(reopened, "manual", .{ .manual = "focus" }, 7, 3, .{});
    const manual = try Session.open(&rt, s.event_log.journal.path, null);
    defer manual.destroy();
    try std.testing.expectEqual(1, manual.historyItems().len);
    try std.testing.expectEqualStrings(
        \\{"role":"user","content":"[Summary of the earlier conversation]\nmanual"}
    , manual.historyItems()[0]);
    try std.testing.expectEqual(reopened.historyBytes(), manual.historyBytes());
    try std.testing.expectEqual(2, manual.context.user_messages.items.len);
}

test "context budget oversized tool history becomes one bounded portable excerpt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const call = try model_io.functionOutputItem(a, "call", &@as([6000]u8, @splat('x')));
    const request = try model_io.messageItem(a, "user", "focus");
    const items = try summaryInput(a, &.{call}, request, 1000, .responses);
    try std.testing.expectEqual(2, items.len);
    try std.testing.expectEqualStrings("user", try field(a, items[0], "role"));
    try std.testing.expect(std.mem.indexOf(u8, items[0], "omitted") != null);
    try std.testing.expect(items[0].len < 1000);
    try std.testing.expectEqualStrings(request, items[1]);
}
