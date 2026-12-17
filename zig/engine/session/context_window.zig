const std = @import("std");
const frames = @import("../../core/protocol/frames.zig");
const journal_mod = @import("journal.zig");
const harness_mod = @import("../extensibility/harness/harness.zig");
const EventLog = @import("event_log.zig").EventLog;
const Session = @import("session.zig").Session;
const Allocator = std.mem.Allocator;
const Custom = @import("custom.zig").State;
const ContextBreakdown = @import("../../core/protocol/events.zig").ContextBreakdown;

/// Legacy UI/trace reference. Decisions use context_budget.
pub const AUTO_COMPACT_BYTES = 400 * 1024;

pub const CompactionTrigger = union(enum) {
    automatic: usize, // byte threshold
    manual: []const u8, // requested focus
};

pub const PendingSkill = struct {
    name: []u8,
    source: []u8,
    content: []u8,
    body: []u8,

    pub fn deinit(self: *PendingSkill, a: Allocator) void {
        a.free(self.name);
        a.free(self.source);
        a.free(self.content);
        a.free(self.body);
        self.* = undefined;
    }
};

/// Events outside this set do not change the rebuilt model context. Skipping
/// them before JSON parsing keeps large journals (hook audits, spans, tool
/// traces) cheap to resume.
fn replayRelevant(line: []const u8) bool {
    const head = "{\"type\":\"";
    if (!std.mem.startsWith(u8, line, head)) return true;
    const rest = line[head.len..];
    const quote = std.mem.indexOfScalar(u8, rest, '"') orelse return true;
    const kind = rest[0..quote];
    if (quote + 1 >= rest.len or rest[quote + 1] != ',') return true;
    if (std.mem.eql(u8, kind, "event")) {
        if (std.mem.indexOf(u8, line, "\"event\":\"") == null) return true;
        return std.mem.indexOf(u8, line, "\"event\":\"session.custom_message\"") != null or
            std.mem.indexOf(u8, line, "\"event\":\"user.message\"") != null or
            std.mem.indexOf(u8, line, "\"event\":\"session.anthropic_warning_shown\"") != null;
    }
    if (std.mem.eql(u8, kind, "item") or std.mem.eql(u8, kind, "compaction") or
        std.mem.eql(u8, kind, "branch_summary") or std.mem.eql(u8, kind, "undo") or
        std.mem.eql(u8, kind, "redo") or std.mem.eql(u8, kind, "session_info")) return true;
    if (std.mem.eql(u8, kind, "turn") or std.mem.eql(u8, kind, "semantic") or
        std.mem.eql(u8, kind, "usage") or std.mem.eql(u8, kind, "session")) return false;
    return true;
}

pub const ContextWindow = struct {
    allocator: Allocator,
    io: std.Io,
    /// Shared with Session so readers may snapshot history and other state together.
    mutex: *std.Io.Mutex,
    /// Model items on the current path (compaction and notices applied).
    history: std.ArrayList([]u8) = .empty,
    custom: Custom = .{},
    /// Real user message texts on the current path (survive compaction for reviewer).
    user_messages: std.ArrayList([]u8) = .empty,
    history_bytes: usize = 0,
    /// Character counts for the last assembled request, used only to estimate
    /// the live `context_breakdown` token shares.
    history_chars: usize = 0,
    prompt_system_chars: usize = 0,
    prompt_tools_chars: usize = 0,
    /// The prefix before the last successful model response
    /// was measured by the provider, including instructions and cached input.
    measurement: ?Measurement = null,
    usage: @import("usage.zig").Ledger = .{},
    last_text: []u8,
    /// Messages for the model, appended at the next point where the history
    /// may take a message (never between a function call and its output).
    notices: std.ArrayList([]u8) = .empty,
    /// Current kernel only. Keep import diagnostics out of durable model history.
    python_skills: []u8 = &.{},
    /// Inline skill bodies queued by `skills.invoke` to be appended after all
    /// `function_call_output` items of the current model step.
    pending_skills: std.ArrayList(PendingSkill) = .empty,
    /// Optional model override (e.g. routed subagent model).
    model_override: ?[]u8 = null,
    /// Compaction-window frozen system prompt prefix and its dynamic section snapshots.
    frozen_instructions: ?harness_mod.InstructionsResult = null,
    frozen_mode_section: ?[]u8 = null,
    frozen_skills_index: ?[]u8 = null,
    frozen_agents_index: ?[]u8 = null,
    frozen_mcp_index: ?[]u8 = null,

    pub const Measurement = struct { key: u64, items: usize, tokens: u64 };

    pub fn init(a: Allocator, io: std.Io, mutex: *std.Io.Mutex) !ContextWindow {
        return .{ .allocator = a, .io = io, .mutex = mutex, .last_text = try a.dupe(u8, "") };
    }

    pub fn deinit(self: *ContextWindow) void {
        const a = self.allocator;
        self.usage.deinit(a);
        self.custom.deinit(a);
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        for (self.user_messages.items) |m| a.free(m);
        self.user_messages.deinit(a);
        for (self.notices.items) |n| a.free(n);
        self.notices.deinit(a);
        a.free(self.python_skills);
        for (self.pending_skills.items) |*ps| ps.deinit(a);
        self.pending_skills.deinit(a);
        if (self.model_override) |m| a.free(m);
        self.unfreezeInstructionsLocked();
        a.free(self.last_text);
    }

    pub fn restoreUsage(self: *ContextWindow, m: *journal_mod.Meta) void {
        std.mem.swap(@import("usage.zig").Ledger, &self.usage, &m.usage);
    }

    /// Rebuilds the model history from the entries on the current path.
    pub fn rebuildContext(self: *ContextWindow, log: *EventLog) !void {
        const a = self.allocator;
        const Ctx = struct {
            a: Allocator,
            list: std.ArrayList([]u8) = .empty,
            user_msgs: std.ArrayList([]u8) = .empty,
            custom: Custom = .{},
            failed: bool = false,

            fn push(c: *@This(), item: []u8) void {
                c.list.append(c.a, item) catch {
                    c.a.free(item);
                    c.failed = true;
                };
            }

            fn pushValue(c: *@This(), v: std.json.Value) void {
                c.push(frames.stringifyValue(c.a, v) catch {
                    c.failed = true;
                    return;
                });
            }

            fn each(c: *@This(), _: u64, kind: journal_mod.Kind, obj: std.json.ObjectMap) void {
                switch (kind) {
                    .session_info, .event => c.custom.replay(c.a, &c.list, obj) catch {
                        c.failed = true;
                    },
                    .item => {
                        const v = obj.get("item") orelse return;
                        const item_str = frames.stringifyValue(c.a, v) catch {
                            c.failed = true;
                            return;
                        };
                        c.push(item_str);
                        if (c.failed) return;
                        if (extractRealUserMessage(c.a, item_str) catch {
                            c.failed = true;
                            return;
                        }) |msg| {
                            c.user_msgs.append(c.a, msg) catch {
                                c.a.free(msg);
                                c.failed = true;
                            };
                        }
                    },
                    .branch_summary => {
                        const summary = frames.getStringField(obj, "summary") orelse return;
                        c.push(journal_mod.messageItem(c.a, "user", summary) catch {
                            c.failed = true;
                            return;
                        });
                    },
                    .compaction => {
                        for (c.list.items) |h| c.a.free(h);
                        c.list.clearRetainingCapacity();
                        if (obj.get("native")) |v| c.pushValue(v);
                        c.push(journal_mod.summaryItem(c.a, frames.getStringField(obj, "summary") orelse "") catch {
                            c.failed = true;
                            return;
                        });
                        // These are copies of earlier entries, not new user turns.
                        if (obj.get("retained")) |v| {
                            if (v == .array) for (v.array.items) |item| c.pushValue(item);
                        }
                    },
                    .undo, .redo => {
                        const text = frames.getStringField(obj, "notice") orelse return;
                        c.push(journal_mod.messageItem(c.a, "developer", text) catch {
                            c.failed = true;
                            return;
                        });
                    },
                    else => {},
                }
            }
        };
        var ctx = Ctx{ .a = a };
        errdefer {
            ctx.custom.deinit(a);
            for (ctx.list.items) |h| a.free(h);
            ctx.list.deinit(a);
            for (ctx.user_msgs.items) |m| a.free(m);
            ctx.user_msgs.deinit(a);
        }
        {
            log.mutex.lockUncancelable(self.io);
            defer log.mutex.unlock(self.io);
            var set = try log.journal.pathSet(a);
            defer set.deinit(a);
            try log.journal.forEachInFiltered(&set, &ctx, Ctx.each, replayRelevant);
        }
        if (ctx.failed) return error.OutOfMemory;
        var bytes: usize = 0;
        var chars: usize = 0;
        for (ctx.list.items) |h| {
            bytes += journal_mod.contextBytes(h);
            chars += std.unicode.utf8CountCodepoints(h) catch h.len;
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        self.history = ctx.list;
        self.custom.deinit(a);
        self.custom = ctx.custom;
        for (self.user_messages.items) |m| a.free(m);
        self.user_messages.deinit(a);
        self.user_messages = ctx.user_msgs;
        self.history_bytes = bytes;
        self.history_chars = chars;
        self.measurement = null;
        self.unfreezeInstructionsLocked();
    }

    /// Appends one Responses API input item: an `item` entry plus the
    /// in-memory history.
    pub fn appendHistory(self: *ContextWindow, s: *Session, item_json: []const u8) !void {
        const a = self.allocator;
        const dup = try a.dupe(u8, item_json);
        errdefer a.free(dup);
        const dup_chars = std.unicode.utf8CountCodepoints(dup) catch dup.len;
        const umsg = try extractRealUserMessage(a, item_json);
        errdefer if (umsg) |m| a.free(m);

        try s.event_log.appendHistoryItem(s, item_json);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.history.ensureUnusedCapacity(a, 1);
        if (umsg != null) try self.user_messages.ensureUnusedCapacity(a, 1);
        self.history.appendAssumeCapacity(dup);
        self.history_bytes += journal_mod.contextBytes(dup);
        self.history_chars += dup_chars;
        if (umsg) |m| self.user_messages.appendAssumeCapacity(m);
    }

    /// Records a compaction: a `compaction` entry (the file is never
    /// rewritten) and a history that starts over from the summary.
    /// Caller holds the turn.
    pub fn appendCompaction(self: *ContextWindow, s: *Session, summary: []const u8, trigger: CompactionTrigger, input_tokens: ?u64, output_tokens: ?u64) !void {
        return self.appendCompactionWindow(s, summary, trigger, input_tokens, output_tokens, .{});
    }

    pub const Replacement = struct {
        native: ?[]const u8 = null,
        retained: []const []const u8 = &.{},
        estimated_tokens: ?u64 = null,
        threshold_tokens: ?u64 = null,
    };

    const RawItem = struct {
        json: []const u8,
        pub fn jsonStringify(self: RawItem, out: *std.json.Stringify) std.json.Stringify.Error!void {
            try out.print("{s}", .{self.json});
        }
    };

    /// Commit the replacement as one entry. Re-appending the tail as new
    /// journal items would duplicate real messages, calls and reviewer input.
    pub fn appendCompactionWindow(self: *ContextWindow, s: *Session, summary: []const u8, trigger: CompactionTrigger, input_tokens: ?u64, output_tokens: ?u64, replacement: Replacement) !void {
        const a = self.allocator;
        var next: std.ArrayList([]u8) = .empty;
        errdefer {
            for (next.items) |h| a.free(h);
            next.deinit(a);
        }
        try next.ensureTotalCapacity(a, 2 + replacement.retained.len);
        if (replacement.native) |native| next.appendAssumeCapacity(try a.dupe(u8, native));
        next.appendAssumeCapacity(try journal_mod.summaryItem(a, summary));
        const retained = try a.alloc(RawItem, replacement.retained.len);
        defer a.free(retained);
        for (retained, replacement.retained) |*raw, item| {
            raw.* = .{ .json = item };
            next.appendAssumeCapacity(try a.dupe(u8, item));
        }
        var bytes: usize = 0;
        var chars: usize = 0;
        for (next.items) |h| {
            bytes += journal_mod.contextBytes(h);
            chars += std.unicode.utf8CountCodepoints(h) catch h.len;
        }
        const entry = try std.json.Stringify.valueAlloc(a, .{
            .summary = summary,
            .native = if (replacement.native) |n| RawItem{ .json = n } else null,
            .retained = if (retained.len > 0) retained else null,
            .trigger = @tagName(trigger),
            .focus = if (trigger == .manual and trigger.manual.len > 0) trigger.manual else null,
            .before_bytes = self.historyBytes(),
            .before_items = self.historyItems().len,
            .after_bytes = bytes,
            .threshold_bytes = if (trigger == .automatic) trigger.automatic else null,
            .estimated_tokens = replacement.estimated_tokens,
            .threshold_tokens = replacement.threshold_tokens,
            .summary_input_tokens = input_tokens,
            .summary_output_tokens = output_tokens,
        }, .{ .emit_null_optional_fields = false });
        defer a.free(entry);
        const payload = try std.json.Stringify.valueAlloc(a, .{ .summary = summary }, .{});
        defer a.free(payload);
        try s.event_log.appendCompaction(s, entry, payload);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.history.items) |h| a.free(h);
        self.history.deinit(a);
        self.history = next;
        self.history_bytes = bytes;
        self.history_chars = chars;
        self.measurement = null;
        self.unfreezeInstructionsLocked();
    }

    /// History items for an LLM request. Valid while the caller holds the turn
    /// (only the turn owner mutates history).
    pub fn historyItems(self: *ContextWindow) []const []const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.history.items;
    }

    /// Copies real user message texts under `self.mutex`, preserving order
    /// across compactions. Safe to call on a root session from a subagent thread.
    pub fn copyUserHistory(self: *ContextWindow, a: Allocator) !std.ArrayList([]u8) {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |item| a.free(item);
            out.deinit(a);
        }
        for (self.user_messages.items) |msg| {
            try out.append(a, try a.dupe(u8, msg));
        }
        return out;
    }

    pub fn historyBytes(self: *ContextWindow) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.history_bytes;
    }

    /// Queues a message for the model (e.g. "the kernel was revived").
    pub fn queueNotice(self: *ContextWindow, text: []const u8) void {
        const dup = self.allocator.dupe(u8, text) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.notices.append(self.allocator, dup) catch self.allocator.free(dup);
    }

    /// Appends queued notices to the history. Call only where a message may
    /// follow (not between a function call and its output). Turn owner only.
    pub fn flushNotices(self: *ContextWindow, s: *Session) void {
        var pending: std.ArrayList([]u8) = .empty;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            std.mem.swap(std.ArrayList([]u8), &pending, &self.notices);
        }
        defer {
            for (pending.items) |n| self.allocator.free(n);
            pending.deinit(self.allocator);
        }
        for (pending.items) |text| {
            const item = journal_mod.messageItem(self.allocator, "developer", text) catch continue;
            defer self.allocator.free(item);
            self.appendHistory(s, item) catch |err|
                std.log.warn("notice append failed for {s}: {s}", .{ s.id, @errorName(err) });
        }
    }

    pub fn setLastText(self: *ContextWindow, text: []const u8) void {
        const dup = self.allocator.dupe(u8, text) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.allocator.free(self.last_text);
        self.last_text = dup;
    }

    pub fn lastTextDup(self: *ContextWindow) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.allocator.dupe(u8, self.last_text);
    }

    pub const WindowInstructions = struct {
        instructions: []u8,
        delta_notice: ?[]u8,

        pub fn deinit(self: *WindowInstructions, a: Allocator) void {
            a.free(self.instructions);
            if (self.delta_notice) |n| a.free(n);
            self.* = undefined;
        }
    };

    pub fn unfreezeInstructionsLocked(self: *ContextWindow) void {
        const a = self.allocator;
        if (self.frozen_instructions) |*prompt| prompt.deinit(a);
        self.frozen_instructions = null;
        inline for (.{ "frozen_mode_section", "frozen_skills_index", "frozen_agents_index", "frozen_mcp_index" }) |field| {
            if (@field(self, field)) |buf| {
                a.free(buf);
                @field(self, field) = null;
            }
        }
    }

    pub fn setModelOverride(self: *ContextWindow, model: []const u8) !void {
        const trimmed = std.mem.trim(u8, model, " \r\n\t");
        const dup = if (trimmed.len > 0) try self.allocator.dupe(u8, trimmed) else null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.model_override) |old| self.allocator.free(old);
        self.model_override = dup;
        self.unfreezeInstructionsLocked();
    }

    pub fn modelOverrideDup(self: *ContextWindow, a: Allocator) !?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.model_override) |m| try a.dupe(u8, m) else null;
    }

    pub fn effectiveModelDup(self: *ContextWindow, a: Allocator, default_model: []const u8) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return try a.dupe(u8, self.model_override orelse default_model);
    }

    pub fn hasFrozenInstructions(self: *ContextWindow) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.frozen_instructions != null;
    }

    pub fn frozenPrompt(self: *ContextWindow, selector: []const u8) !?harness_mod.InstructionsResult {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const fi = if (self.frozen_instructions) |*prompt| prompt else return null;
        if (!std.mem.eql(u8, fi.selector, selector)) return null;
        return try fi.promptCopy(self.allocator);
    }

    /// Freezes the assembled instructions for the current compaction window.
    /// Any mid-window changes to dynamic sections are emitted once as a trailing
    /// developer notice instead of mutating the cached system prompt prefix.
    pub fn resolveWindowInstructions(self: *ContextWindow, current: *const harness_mod.InstructionsResult) !WindowInstructions {
        const a = self.allocator;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.frozen_instructions) |fi| {
            if (!std.mem.eql(u8, fi.selector, current.selector)) self.unfreezeInstructionsLocked();
        }
        if (self.frozen_instructions == null) {
            errdefer self.unfreezeInstructionsLocked();
            self.frozen_instructions = try current.promptCopy(a);
            self.frozen_mode_section = try a.dupe(u8, current.mode_section);
            self.frozen_skills_index = try a.dupe(u8, current.skills_index);
            self.frozen_agents_index = try a.dupe(u8, current.agents_index);
            self.frozen_mcp_index = try a.dupe(u8, current.mcp_index);
            return .{ .instructions = try a.dupe(u8, current.text), .delta_notice = null };
        }

        const sections = .{
            .{ "frozen_mode_section", current.mode_section, "Permission mode" },
            .{ "frozen_skills_index", current.skills_index, "Skills index" },
            .{ "frozen_agents_index", current.agents_index, "Subagents index" },
            .{ "frozen_mcp_index", current.mcp_index, "MCP servers index" },
        };
        var delta: std.Io.Writer.Allocating = .init(a);
        defer delta.deinit();
        inline for (sections) |sec| {
            const field = sec[0];
            const next_val = sec[1];
            const label = sec[2];
            const prev_val = @field(self, field) orelse "";
            if (!std.mem.eql(u8, prev_val, next_val)) {
                const updated = try a.dupe(u8, next_val);
                if (@field(self, field)) |old| a.free(old);
                @field(self, field) = updated;
                if (delta.written().len == 0) {
                    try delta.writer.writeAll("[Session update — system prompt prefix frozen for prompt cache]");
                }
                const body = std.mem.trim(u8, next_val, " \r\n\t");
                try delta.writer.print("\n\n### {s}\n{s}", .{ label, if (body.len > 0) body else "(none)" });
            }
        }
        return .{
            .instructions = try a.dupe(u8, self.frozen_instructions.?.text),
            .delta_notice = if (delta.written().len > 0) try delta.toOwnedSlice() else null,
        };
    }

    /// Records the character counts of the prompt used for the next request.
    /// `tools_chars` covers the skills, agents and MCP indexes plus the tool schema.
    pub fn setPromptChars(self: *ContextWindow, system_chars: usize, tools_chars: usize) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.prompt_system_chars = system_chars;
        self.prompt_tools_chars = tools_chars;
    }

    /// Estimated share of the provider-reported input tokens per category.
    /// Character ratios approximate tokens, then scale to the reported total
    /// so the three categories sum to it exactly.
    pub fn contextBreakdown(self: *ContextWindow) ?ContextBreakdown {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const tokens = if (self.measurement) |m| m.tokens else return null;
        return scaleBreakdown(tokens, self.prompt_system_chars, self.prompt_tools_chars, self.history_chars);
    }

    pub const UsageSnapshot = struct {
        billing: @import("../../core/protocol/usage.zig").Billing,
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_creation_tokens: u64,
        cache_reported: bool,
        prefix_frozen: bool,
        last_input: ?u64,
    };

    pub fn usageSnapshot(self: *ContextWindow) UsageSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.snapshotLocked();
    }

    pub fn usageDetails(self: *ContextWindow, arena: Allocator) !UsageSnapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var snapshot = self.snapshotLocked();
        snapshot.billing = try self.usage.snapshot(arena);
        return snapshot;
    }

    fn snapshotLocked(self: *ContextWindow) UsageSnapshot {
        const own = self.usage.own;
        return .{
            .billing = .{ .own = own },
            .input_tokens = own.input_tokens,
            .output_tokens = own.output_tokens,
            .cache_read_tokens = own.cache_read_tokens,
            .cache_creation_tokens = own.cache_creation_tokens,
            .cache_reported = self.usage.cache_reported,
            .prefix_frozen = self.frozen_instructions != null,
            .last_input = if (self.measurement) |m| m.tokens else null,
        };
    }

    /// Counts reported tokens and journals which counts the provider supplied for this request.
    pub fn addUsage(self: *ContextWindow, s: *Session, row: @import("../llm/pricing.zig").Record) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.usage.add(self.allocator, row) catch |err|
                std.log.warn("usage breakdown failed for {s}: {s}", .{ s.id, @errorName(err) });
        }
        const extra = std.json.Stringify.valueAlloc(self.allocator, row, .{ .emit_null_optional_fields = false }) catch return;
        defer self.allocator.free(extra);
        _ = s.appendEntry(.{ .kind = .usage }, extra, .leaf) catch |err|
            std.log.warn("usage append failed for {s}: {s}", .{ s.id, @errorName(err) });
    }

    pub fn totalTokens(self: *ContextWindow) u64 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.usage.own.input_tokens + self.usage.own.output_tokens;
    }

    pub fn hasLoadedSkill(self: *ContextWindow, name: []const u8, body: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.pending_skills.items) |ps| {
            if (std.mem.eql(u8, ps.name, name) and std.mem.eql(u8, ps.body, body)) return true;
        }
        for (self.history.items) |item_json| {
            if (std.mem.indexOf(u8, item_json, "\"role\":\"user\"") == null) continue;
            var p = std.json.parseFromSlice(std.json.Value, self.allocator, item_json, .{}) catch continue;
            defer p.deinit();
            if (p.value != .object) continue;
            const c = frames.getStringField(p.value.object, "content") orelse continue;
            if (parseSkillMessage(c)) |parsed| {
                if (std.mem.eql(u8, parsed.name, name) and std.mem.eql(u8, parsed.body, body)) return true;
            }
        }
        return false;
    }

    pub fn queueSkillInjection(self: *ContextWindow, name: []const u8, source: []const u8, content: []const u8, body: []const u8) !void {
        const a = self.allocator;
        const n_dup = try a.dupe(u8, name);
        errdefer a.free(n_dup);
        const s_dup = try a.dupe(u8, source);
        errdefer a.free(s_dup);
        const c_dup = try a.dupe(u8, content);
        errdefer a.free(c_dup);
        const b_dup = try a.dupe(u8, body);
        errdefer a.free(b_dup);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.pending_skills.append(a, .{ .name = n_dup, .source = s_dup, .content = c_dup, .body = b_dup });
    }

    pub fn flushSkillInjections(self: *ContextWindow, s: *Session) void {
        var pending: std.ArrayList(PendingSkill) = .empty;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            std.mem.swap(std.ArrayList(PendingSkill), &pending, &self.pending_skills);
        }
        defer {
            for (pending.items) |*ps| ps.deinit(self.allocator);
            pending.deinit(self.allocator);
        }
        for (pending.items) |ps| {
            const item = journal_mod.messageItem(self.allocator, "user", ps.content) catch continue;
            defer self.allocator.free(item);
            self.appendHistory(s, item) catch |err| {
                std.log.warn("skill append failed for {s}: {s}", .{ s.id, @errorName(err) });
                continue;
            };
            var o = frames.JsonObject.init(self.allocator) catch continue;
            defer o.deinit();
            o.str("name", ps.name) catch continue;
            o.str("source", ps.source) catch continue;
            o.str("via", "model") catch continue;
            const json = o.finish() catch continue;
            defer self.allocator.free(json);
            s.emitJson(.@"skill.loaded", json, true);
        }
    }
};

/// Scales character shares to `tokens`; the rounding remainder goes to messages.
pub fn scaleBreakdown(tokens: u64, system_chars: usize, tools_chars: usize, message_chars: usize) ?ContextBreakdown {
    const total = system_chars + tools_chars + message_chars;
    if (tokens == 0 or total == 0) return null;
    const share = struct {
        fn of(count: usize, of_total: usize, whole: u64) u64 {
            return @intCast((@as(u128, whole) * @as(u128, count)) / @as(u128, of_total));
        }
    };
    const system_tokens = share.of(system_chars, total, tokens);
    const tools_tokens = share.of(tools_chars, total, tokens);
    return .{
        .system_tokens = @intCast(system_tokens),
        .tools_tokens = @intCast(tools_tokens),
        .messages_tokens = @intCast(tokens - system_tokens - tools_tokens),
    };
}

pub const ParsedSkillMsg = struct {
    name: []const u8,
    body: []const u8,
    via_user: bool,
    invoke_raw: ?[]const u8,
};

pub fn parseSkillMessage(content: []const u8) ?ParsedSkillMsg {
    if (!std.mem.startsWith(u8, content, "<skill ")) return null;
    const tag_end = std.mem.indexOf(u8, content, ">\n") orelse return null;
    const header = content[0..tag_end];
    const body_start = tag_end + 2;
    const suffix = "\n</skill>";
    if (body_start > content.len or !std.mem.endsWith(u8, content[body_start..], suffix)) return null;
    const body = content[body_start .. content.len - suffix.len];
    const name = findXmlAttr(header, "name") orelse return null;
    const via = findXmlAttr(header, "via");
    const via_user = if (via) |v| std.mem.eql(u8, v, "user") else false;
    const invoke_raw = findXmlAttr(header, "invoke");
    return .{ .name = name, .body = body, .via_user = via_user, .invoke_raw = invoke_raw };
}

fn findXmlAttr(tag: []const u8, attr: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < tag.len) : (i += 1) {
        if (i > 0 and tag[i - 1] != ' ') continue;
        if (!std.mem.startsWith(u8, tag[i..], attr)) continue;
        const eq = i + attr.len;
        if (eq + 1 >= tag.len or tag[eq] != '=' or tag[eq + 1] != '"') continue;
        var j = eq + 2;
        while (j < tag.len) : (j += 1) {
            if (tag[j] == '\\' and j + 1 < tag.len) {
                j += 1;
                continue;
            }
            if (tag[j] == '"') return tag[eq + 2 .. j];
        }
        return null;
    }
    return null;
}

pub fn writeEscapedAttr(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeByte(c),
        }
    }
}

fn unescapeAttrAlloc(a: Allocator, s: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            switch (s[i]) {
                'n' => try aw.writer.writeByte('\n'),
                'r' => try aw.writer.writeByte('\r'),
                else => |c| try aw.writer.writeByte(c),
            }
        } else {
            try aw.writer.writeByte(s[i]);
        }
    }
    return aw.toOwnedSlice();
}

/// Extracts the text of a real user message item, skipping daemon notices,
/// compaction summaries, direct `!` shell transcripts, and model-loaded skills.
/// User-invoked `/skill args` messages yield only the command line the user typed.
pub fn extractRealUserMessage(a: Allocator, item_json: []const u8) !?[]u8 {
    if (std.mem.indexOf(u8, item_json, "\"role\":\"user\"") == null) return null;
    var p = std.json.parseFromSlice(std.json.Value, a, item_json, .{}) catch return null;
    defer p.deinit();
    if (p.value != .object) return null;
    const is_user = std.mem.eql(u8, frames.getStringField(p.value.object, "role") orelse "", "user");
    if (!is_user) return null;
    const content = p.value.object.get("content") orelse return null;
    if (content == .array) {
        for (content.array.items) |part| {
            if (part == .object) if (frames.getStringField(part.object, "text")) |text| return try a.dupe(u8, text);
        }
        return try a.dupe(u8, "[Image]");
    }
    if (content != .string) return null;
    const t = content.string;
    if (std.mem.startsWith(u8, t, "[pylon]") or
        std.mem.startsWith(u8, t, "[Summary of the earlier conversation]") or
        std.mem.startsWith(u8, t, "[User ran shell command]") or
        std.mem.startsWith(u8, t, "[autonomous-continuation"))
    {
        return null;
    }
    if (parseSkillMessage(t)) |sm| {
        if (!sm.via_user) return null;
        if (sm.invoke_raw) |inv| return try unescapeAttrAlloc(a, inv);
        return null;
    }
    if (std.mem.startsWith(u8, t, "<skill ")) return null;
    return try a.dupe(u8, t);
}

test "context breakdown scales character shares to reported input tokens" {
    const b = scaleBreakdown(2000, 400, 100, 500).?;
    try std.testing.expectEqual(@as(i64, 800), b.system_tokens);
    try std.testing.expectEqual(@as(i64, 200), b.tools_tokens);
    try std.testing.expectEqual(@as(i64, 1000), b.messages_tokens);
    try std.testing.expectEqual(@as(i64, 2000), b.system_tokens + b.tools_tokens + b.messages_tokens);
    // Flooring leaves the rounding remainder with messages.
    const r = scaleBreakdown(100, 1, 1, 1).?;
    try std.testing.expectEqual(@as(i64, 33), r.system_tokens);
    try std.testing.expectEqual(@as(i64, 33), r.tools_tokens);
    try std.testing.expectEqual(@as(i64, 34), r.messages_tokens);
    try std.testing.expect(scaleBreakdown(0, 10, 10, 10) == null);
    try std.testing.expect(scaleBreakdown(100, 0, 0, 0) == null);
}

test "context breakdown requires a measured input total" {
    const a = std.testing.allocator;
    var mutex: std.Io.Mutex = .init;
    var window = try ContextWindow.init(a, undefined, &mutex);
    defer window.deinit();
    window.setPromptChars(60, 20);
    window.history_chars = 20;
    try std.testing.expect(window.contextBreakdown() == null);
    window.measurement = .{ .key = 0, .items = 0, .tokens = 1000 };
    const b = window.contextBreakdown().?;
    try std.testing.expectEqual(@as(i64, 600), b.system_tokens);
    try std.testing.expectEqual(@as(i64, 200), b.tools_tokens);
    try std.testing.expectEqual(@as(i64, 200), b.messages_tokens);
}
