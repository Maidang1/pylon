//! Patch review, model evidence requests and the durable review result.
const std = @import("std");
const llm = @import("../llm/responses.zig");
const session_mod = @import("../session/session.zig");
const Session = session_mod.Session;
const spans = @import("../session/spans.zig");
const Span = spans.Span;
const model_io = @import("model_io.zig");

const review_tool = @embedFile("review-tool.json");
const review_schema = @embedFile("review-result.json");

const review_git = @import("../../core/git.zig");
const wire = @import("../../core/protocol/wire.zig");

pub fn reviewThread(s: *Session, request: std.json.Parsed(wire.ReviewRequest)) void {
    defer request.deinit();
    defer s.end();
    const turn = Span.begin(s, .Turn, null, "Review", null);
    var status: spans.Status = .completed;
    defer turn.finish(status);
    review(s, request.value, turn.id) catch |err| {
        status = spans.errorStatus(err);
        switch (err) {
            error.Cancelled => s.emitError("Review interrupted.", .{}),
            error.ModelFailed, error.ReviewPatchFailed => {},
            else => s.emitError("Review failed: {s}", .{@errorName(err)}),
        }
    };
}

fn review(s: *Session, request: wire.ReviewRequest, turn_id: spans.Id) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var selection = review_git.Review{ .request = request };
    const patch = switch (try selection.patch(a, s.rt.io, s.workspace.path, &s.turn.shell_cancel)) {
        .failure => |reason| {
            s.emitError("Could not read workspace changes: {s}", .{reason});
            return error.ReviewPatchFailed;
        },
        .text => |value| value,
    };
    if (patch.len == 0) {
        const message = if (request.target == .uncommitted) "No workspace changes." else "No changes in the selected review range.";
        s.emitJson(.@"review.result", try std.json.Stringify.valueAlloc(a, .{ .text = message, .summary = message, .diff = "", .findings = [_]std.json.Value{} }, .{}), true);
        return;
    }
    const input = if (request.focus.len == 0) patch else try a.print("{s}\n\n{s}", .{ request.focus, patch });
    var settings = try s.rt.llmSnapshot();
    defer settings.deinit(s.allocator);
    var cfg = settings.config();
    if (try s.modelOverrideDup(a)) |model| cfg.model = model;
    var items: std.ArrayList([]const u8) = .empty;
    try items.append(a, try model_io.messageItem(a, "user", input));
    for (0..12) |step| {
        const model = Span.begin(s, .ModelStep, turn_id, "Review patch", null);
        var status: spans.Status = .completed;
        defer model.finish(status);
        errdefer status = if (s.isCancelled()) .interrupted else .failed;
        const outcome = try llm.stream(a, s.rt.io, cfg, .{
            .instructions = "Review the supplied Git patch for actionable regressions. Use review_search to check callers and assumptions. Report only findings introduced by the patch, highest priority first (P0 to P3). Include path and line and explain the failing scenario. Uncommitted evidence reads the live working tree. Mention omitted or unreviewable files in the summary.",
            .items = items.items,
            .tool_schema = review_tool,
            .output_schema = review_schema,
            .with_tools = step < 11,
        }, .{}, &s.turn.cancel);
        const answer = switch (outcome) {
            .failed => |msg| {
                s.emitEvent(.{ .@"error" = .{ .message = msg } }, true);
                return error.ModelFailed;
            },
            .ok => |result| result,
        };
        s.addUsage(answer.input_tokens, answer.output_tokens, answer.cache_read_tokens, answer.cache_creation_tokens);
        if (answer.calls.items.len == 0 and !answer.commentary_only and !answer.provider_continuation) {
            const Finding = struct { priority: enum { P0, P1, P2, P3 }, path: []const u8, line: u32, message: []const u8 };
            const open = std.mem.indexOfScalar(u8, answer.text, '{') orelse return error.InvalidReviewResponse;
            const close = std.mem.lastIndexOfScalar(u8, answer.text, '}') orelse return error.InvalidReviewResponse;
            if (close <= open) return error.InvalidReviewResponse;
            const result = try std.json.parseFromSliceLeaky(struct { summary: []const u8, findings: []Finding }, a, answer.text[open .. close + 1], .{ .ignore_unknown_fields = true });
            var rendered: std.Io.Writer.Allocating = .init(a);
            for (result.findings) |finding| try rendered.writer.print("[{s}] {s}:{d} {s}\n", .{ @tagName(finding.priority), finding.path, finding.line, finding.message });
            try rendered.writer.writeAll(result.summary);
            s.emitJson(.@"review.result", try std.json.Stringify.valueAlloc(a, .{ .text = rendered.written(), .summary = result.summary, .findings = result.findings }, .{}), true);
            return;
        }
        if (answer.native_history) |item| try items.append(a, item);
        if (answer.text.len > 0) try items.append(a, try model_io.messageItem(a, "assistant", answer.text));
        for (answer.calls.items) |call| try items.append(a, try model_io.functionCallItem(a, call));
        for (answer.calls.items) |call| {
            const tool = Span.begin(s, .ToolExecution, model.id, call.name, call.call_id);
            var tool_status: spans.Status = .completed;
            defer tool.finish(tool_status);
            errdefer tool_status = if (s.isCancelled()) .interrupted else .failed;
            const args = std.json.parseFromSliceLeaky(struct { query: []const u8 }, a, call.arguments, .{ .ignore_unknown_fields = true }) catch null;
            const result = if (std.mem.eql(u8, call.name, "review_search") and args != null)
                try review_git.reviewEvidence(a, s.rt.io, s.workspace.path, &s.turn.shell_cancel, selection.evidence_rev, args.?.query)
            else blk: {
                tool_status = .skipped;
                break :blk "Use review_search with one string query.";
            };
            try items.append(a, try model_io.functionOutputItem(a, call.call_id, result));
        }
    }
    return error.ReviewDidNotFinish;
}
