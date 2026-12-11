//! Generate a context summary and reinject recently invoked skills.
const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const session_mod = @import("../session/session.zig");
const Session = session_mod.Session;
const spans = @import("../session/spans.zig");
const Span = spans.Span;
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
/// Caller holds the turn.
pub fn compactHistory(s: *Session, trigger: session_mod.CompactionTrigger, turn_id: spans.Id) !void {
    const a = s.allocator;
    const history = s.historyItems();
    if (history.len == 0) return;

    const rules = try s.copySkillVisibility(a);
    defer skills_mod.freeVisibilityRules(a, rules);
    var disc = s.workspace.harness.discoverSkills(rules) catch skills_mod.DiscoveryResult{};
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
        if (total_reinject_bytes + msg.len <= MAX_SKILL_REINJECT_TOTAL) {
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
    const items = try std.mem.concat(a, []const u8, &.{ history, &.{request} });
    defer a.free(items);

    var result = try model_io.complete(s, COMPACT_INSTRUCTIONS, items, true, turn_id, "Summarize context");
    defer result.deinit(a);
    const summary = result.text;
    if (std.mem.trim(u8, summary, " \r\n\t").len == 0) return error.EmptySummary;

    var final_summary_w: std.Io.Writer.Allocating = .init(a);
    defer final_summary_w.deinit();
    try final_summary_w.writer.writeAll(summary);
    if (omitted.items.len > 0) {
        try final_summary_w.writer.writeAll("\n\nPreviously invoked skills omitted from this reload: ");
        var idx = omitted.items.len;
        while (idx > 0) : (idx -= 1) {
            if (idx < omitted.items.len) try final_summary_w.writer.writeAll(", ");
            try final_summary_w.writer.writeAll(omitted.items[idx - 1]);
        }
        try final_summary_w.writer.writeAll(". Invoke them again if needed.");
    }

    try s.appendCompaction(final_summary_w.written(), trigger, result.input_tokens, result.output_tokens);

    var r_idx = reinject.items.len;
    while (r_idx > 0) : (r_idx -= 1) {
        const msg_item = try model_io.messageItem(a, "user", reinject.items[r_idx - 1]);
        defer a.free(msg_item);
        try s.appendHistory(msg_item);
    }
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
