//! Reviewed, per-entry continual harness changes. The caller supplies a command arena.
//! A session owns its local store. Only an explicit global request can edit the user store.
const std = @import("std");
const fs = @import("../../../core/fs.zig");
const v = @import("../../../core/values.zig");
const eq = v.eq;
const S = []const u8;
const A = std.mem.Allocator;
const V = std.json.Value;
const cwd = std.Io.Dir.cwd();
pub const Kind = enum { prompt, memory, skill, subagent };
pub const Scope = enum { local, global };
pub const Action = enum { create, update, delete };

pub const Entry = struct {
    id: S,
    kind: Kind,
    title: S,
    content: S,
    scope: Scope,
    path: S = "general",
    reference: V = .{ .object = .empty },
    arguments: V = .{ .object = .empty },
    metadata: V = .{ .object = .empty },
    source: S = "refine",
    created_at: S,
    updated_at: S,
    version: u64,
};

pub const Change = struct {
    action: Action,
    kind: Kind,
    id: S,
    reason: S,
    before: ?Entry,
    after: ?Entry,
    applied: bool = true,
};

pub const Plan = struct {
    id: S,
    scope: Scope,
    change: Change,
    summary: S,
    rationale: S,
    expectedOutcome: S,
    rollbackOf: ?S = null,
    automatic: bool = false,

    pub fn target(self: Plan, a: A) !S {
        return a.print("{s}/{s}/{s}", .{ @tagName(self.scope), @tagName(self.change.kind), self.change.id });
    }
};

pub const Record = struct {
    id: S,
    scope: Scope,
    ts_ms: i64,
    summary: S,
    rationale: S,
    expectedOutcome: S,
    rollbackOf: ?S = null,
    automatic: bool = false,
    harnessStatePath: S,
    appliedEdits: []const Change,
};

fn read(a: A, io: std.Io, path: S) !?S {
    return cwd.readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

pub fn uid(a: A, io: std.Io, prefix: S) !S {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return a.print("{s}{s}", .{ prefix, std.fmt.bytesToHex(bytes, .lower) });
}

pub fn iso(a: A, ms: i64) !S {
    const sec: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divTrunc(ms, 1000)) };
    const day = sec.getEpochDay().calculateYearDay();
    const date = day.calculateMonthDay();
    const time = sec.getDaySeconds();
    return a.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year, @backingInt(date.month), @as(u8, date.day_index) + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(), @as(u16, @intCast(@mod(ms, 1000))),
    });
}

fn json(a: A, data: anytype) !S {
    return std.json.Stringify.valueAlloc(a, data, .{});
}

fn state(a: A, raw: ?S) !V {
    const root = try std.json.parseFromSliceLeaky(V, a, raw orelse
        \\{"schema":1,"entries":{"prompt":{},"memory":{},"skill":{},"subagent":{},"factory":{}},"refinements":[]}
    , .{});
    if (v.integer(root, "schema") != 1 or v.field(root, "entries") != .object or v.field(root, "refinements") != .array) return error.InvalidHarnessState;
    for (std.meta.fieldNames(Kind)) |key| {
        if (v.field(v.field(root, "entries"), key) != .object) return error.InvalidHarnessState;
    }
    return root;
}

fn get(a: A, root: V, kind: Kind, id: S) !?Entry {
    const value = v.field(v.field(v.field(root, "entries"), @tagName(kind)), id);
    if (value == .null) return null;
    return try std.json.parseFromValueLeaky(Entry, a, value, .{ .ignore_unknown_fields = true });
}

fn nonempty(value: V, key: S) ?S {
    const str = v.text(value, key);
    return if (std.mem.trim(u8, str, " \t\r\n").len == 0) null else str;
}

fn object(edit: V, key: S, fallback: V) !V {
    const field = v.field(edit, key);
    if (field == .null) return fallback;
    if (field != .object) return error.ExpectedObject;
    return field;
}

fn same(a: A, left: ?Entry, right: ?Entry) !bool {
    return eq(try json(a, left), try json(a, right));
}

pub fn enabled(a: A, io: std.Io, home: S) !bool {
    // Only user settings can control refinement. Ignore project overrides.
    for ([_]S{ "config.json", "settings.json" }) |name| {
        const raw = try read(a, io, try std.fs.path.join(a, &.{ home, name })) orelse continue;
        const config = std.json.parseFromSliceLeaky(V, a, raw, .{}) catch continue;
        const toggle = v.field(config, "harnessRefinements");
        if (toggle == .bool) return toggle.bool;
    }
    return true;
}

pub const Store = struct {
    a: A,
    io: std.Io,
    scope: Scope,
    path: S,
    history_path: S,

    pub fn init(a: A, io: std.Io, base: S, scope: Scope) !Store {
        if (base.len == 0) return error.MissingHarnessDirectory;
        const root = try std.fs.path.join(a, &.{ base, "harness" });
        if (cwd.statFile(io, root, .{ .follow_symlinks = false })) |info| {
            if (info.kind == .sym_link) return error.HarnessDirectorySymlink;
        } else |err| if (err != error.FileNotFound) return err;
        return .{
            .a = a,
            .io = io,
            .scope = scope,
            .path = try std.fs.path.join(a, &.{ base, "harness", "harness_state.json" }),
            .history_path = try std.fs.path.join(a, &.{ base, "harness", "refinement_history.jsonl" }),
        };
    }

    pub fn forSession(a: A, s: anytype, scope: Scope) !Store {
        return init(a, s.rt.io, if (scope == .global) s.rt.paths.home_dir else s.artifact_dir, scope);
    }

    pub fn load(self: Store) !V {
        return state(self.a, try read(self.a, self.io, self.path));
    }

    pub fn entries(self: Store, kind: ?Kind) ![]const Entry {
        const raw = try read(self.a, self.io, self.path) orelse return &.{};
        return self.entriesFrom(try state(self.a, raw), kind);
    }

    pub fn entriesFrom(self: Store, root: V, kind: ?Kind) ![]const Entry {
        var out: std.ArrayList(Entry) = .empty;
        for (std.meta.tags(Kind)) |k| {
            if (kind != null and kind.? != k) continue;
            const records = v.field(v.field(root, "entries"), @tagName(k));
            for (records.object.values()) |entry| {
                const item = try std.json.parseFromValueLeaky(Entry, self.a, entry, .{ .ignore_unknown_fields = true });
                if (item.scope != self.scope or item.kind != k) return error.InvalidHarnessState;
                try out.append(self.a, item);
            }
        }
        return out.items;
    }

    pub fn plan(self: Store, root: V, answer: V, edit: V) !Plan {
        const a = self.a;
        if (v.field(edit, "scope") != .null and !eq(v.text(edit, "scope"), @tagName(self.scope))) return error.InvalidScope;
        const kind = std.meta.stringToEnum(Kind, v.text(edit, "kind")) orelse return error.UnknownRefinementKind;
        const action = std.meta.stringToEnum(Action, v.text(edit, "action")) orelse return error.InvalidRefinementAction;
        const id = nonempty(edit, "id") orelse if (action == .create) try uid(a, self.io, "entry_") else return error.MissingEntryId;
        if (kind == .prompt and eq(id, "base_system_prompt")) return error.ImmutableSystemPrompt;
        if (std.mem.indexOfAny(u8, id, ":/\\\n\r\t") != null or eq(id, ".") or eq(id, "..")) return error.InvalidEntryId;
        const before = try get(a, root, kind, id);
        if (action == .create and before != null) return error.EntryAlreadyExists;
        if (action != .create and before == null) return error.EntryNotFound;
        var after: ?Entry = null;
        if (action != .delete) {
            const now = try iso(a, std.Io.Clock.real.now(self.io).toMilliseconds());
            const empty: V = .{ .object = .empty };
            const ref = try object(edit, "reference", if (before) |p| p.reference else empty);
            if (kind == .skill and (v.field(edit, "reference") == .null or !eq(v.text(ref, "type"), "python") or
                (nonempty(ref, "import") == null and nonempty(ref, "python_import") == null) or
                (nonempty(ref, "callable") == null and nonempty(ref, "call_pattern") == null))) return error.InvalidPythonSkillReference;
            after = .{
                .kind = kind,
                .id = id,
                .scope = self.scope,
                .title = nonempty(edit, "title") orelse return error.MissingEntryTitle,
                .content = nonempty(edit, "content") orelse return error.MissingEntryContent,
                .path = nonempty(edit, "path") orelse if (before) |p| p.path else "general",
                .reference = ref,
                .arguments = try object(edit, "arguments", if (before) |p| p.arguments else empty),
                .metadata = try object(edit, "metadata", if (before) |p| p.metadata else empty),
                .created_at = if (before) |p| p.created_at else now,
                .updated_at = now,
                .version = if (before) |p| p.version + 1 else 1,
            };
        }
        return .{
            .id = try uid(a, self.io, "edit_"),
            .scope = self.scope,
            .summary = v.text(answer, "summary"),
            .rationale = v.text(answer, "rationale"),
            .expectedOutcome = v.text(answer, "expectedOutcome"),
            .change = .{ .action = action, .id = id, .kind = kind, .before = before, .after = after, .reason = nonempty(edit, "reason") orelse nonempty(answer, "rationale") orelse v.text(answer, "summary") },
        };
    }

    pub fn history(self: Store) ![]const Record {
        const bytes = try read(self.a, self.io, self.history_path) orelse return &.{};
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        var out: std.ArrayList(Record) = .empty;
        while (lines.next()) |line| {
            const record = try std.json.parseFromSliceLeaky(Record, self.a, line, .{ .ignore_unknown_fields = true });
            if (record.scope != self.scope or record.appliedEdits.len != 1) return error.InvalidRefinementHistory;
            try out.append(self.a, record);
        }
        return out.items;
    }

    pub fn inverse(self: Store, id: S) !?Plan {
        const records = try self.history();
        var original: ?Record = null;
        for (records) |r| {
            if (eq(r.id, id)) original = r;
            if (r.rollbackOf) |ref| if (eq(ref, id)) return error.AlreadyRestored;
        }
        const r = original orelse return null;
        const change = r.appliedEdits[0];
        const current = try get(self.a, try self.load(), change.kind, change.id);
        if (!try same(self.a, current, change.after)) return error.TargetChanged;
        return .{
            .id = try uid(self.a, self.io, "undo_"),
            .scope = self.scope,
            .rollbackOf = id,
            .summary = try self.a.print("Rollback {s}", .{id}),
            .rationale = r.summary,
            .expectedOutcome = "Restore the previous entry",
            .change = .{
                .id = change.id,
                .kind = change.kind,
                .reason = try self.a.print("Rollback {s}: {s}", .{ id, change.reason }),
                .action = if (change.before == null) .delete else if (change.after == null) .create else .update,
                .before = change.after,
                .after = change.before,
            },
        };
    }

    // Serialize writers with Runtime.config_mutex. Recheck this entry, not the whole
    // file, so distinct proposals can be approved in any order.
    pub fn apply(self: Store, plan_value: Plan) !void {
        const a = self.a;
        const io = self.io;
        if (plan_value.scope != self.scope) return error.InvalidScope;
        const change = plan_value.change;
        const raw = try read(a, io, self.path);
        var root = try state(a, raw);
        if (!try same(a, try get(a, root, change.kind, change.id), change.before)) return error.TargetChanged;
        const group = root.object.getPtr("entries").?.object.getPtr(@tagName(change.kind)).?;
        if (change.after) |entry| {
            try group.object.put(a, change.id, try std.json.parseFromSliceLeaky(V, a, try json(a, entry), .{}));
        } else _ = group.object.orderedRemove(change.id);
        const now = std.Io.Clock.real.now(io).toMilliseconds();
        const record: Record = .{
            .id = try uid(a, io, "refine_"),
            .scope = self.scope,
            .ts_ms = now,
            .summary = plan_value.summary,
            .rationale = plan_value.rationale,
            .expectedOutcome = plan_value.expectedOutcome,
            .rollbackOf = plan_value.rollbackOf,
            .automatic = plan_value.automatic,
            .harnessStatePath = self.path,
            .appliedEdits = &.{change},
        };
        const event = try json(a, .{
            .id = record.id,
            .trigger = if (record.rollbackOf != null) @as(S, "rollback") else if (record.automatic) "compact" else "manual",
            .changes = .{try a.print("{s} {s}", .{ @tagName(change.action), try plan_value.target(a) })},
            .evidence = change.reason,
            .outcome = record.expectedOutcome,
            .created_at = try iso(a, now),
        });
        try root.object.getPtr("refinements").?.array.append(try std.json.parseFromSliceLeaky(V, a, event, .{}));
        const history_bytes = try read(a, io, self.history_path) orelse "";
        const next = try a.print("{s}{s}\n", .{ history_bytes, try json(a, record) });
        try fs.atomicWriteFile(a, io, self.path, try std.json.Stringify.valueAlloc(a, root, .{ .whitespace = .indent_2 }), .fromMode(0o600));
        fs.atomicWriteFile(a, io, self.history_path, next, .fromMode(0o600)) catch |err| {
            if (raw) |previous| try fs.atomicWriteFile(a, io, self.path, previous, .fromMode(0o600)) else try cwd.deleteFile(io, self.path);
            return err;
        };
    }
};

test "structured refinements review, recheck individual versions, and invert create/update/delete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const store = try Store.init(a, io, try tmp.dir.realPathFileAlloc(io, ".", a), .local);
    const empty = try store.load();
    const memory = try store.plan(empty, .null, try std.json.parseFromSliceLeaky(V, a,
        \\{"action":"create","kind":"memory","id":"env","title":"Fixture","content":"Use temporary fixtures"}
    , .{}));
    const note = try store.plan(empty, .null, try std.json.parseFromSliceLeaky(V, a,
        \\{"action":"create","kind":"prompt","id":"review","title":"Check","content":"Verify before claiming success"}
    , .{}));
    try std.testing.expectEqual(@as(usize, 0), (try store.entries(null)).len);
    try store.apply(note);
    try store.apply(memory);
    try std.testing.expectError(error.TargetChanged, store.apply(memory));
    const first = (try store.history())[1];
    const update = try store.plan(try store.load(), .null, try std.json.parseFromSliceLeaky(V, a,
        \\{"action":"update","kind":"memory","id":"env","title":"Fixture","content":"Prefer local fixtures"}
    , .{}));
    try store.apply(update);
    try std.testing.expectEqual(@as(u64, 2), (try store.entries(.memory))[0].version);
    try std.testing.expectError(error.TargetChanged, store.inverse(first.id));
    const deletion = try store.plan(try store.load(), .null, try std.json.parseFromSliceLeaky(V, a,
        \\{"action":"delete","kind":"memory","id":"env"}
    , .{}));
    try store.apply(deletion);
    const history = try store.history();
    try std.testing.expectEqual(@as(usize, 0), (try store.entries(.memory)).len);
    for ([_]usize{ 3, 2, 1 }) |i| try store.apply((try store.inverse(history[i].id)).?);
    try std.testing.expectEqual(@as(usize, 1), (try store.entries(null)).len);
    try std.testing.expectError(error.AlreadyRestored, store.inverse(first.id));
}

test "reject base prompt edits, scope injection and unusable Python skills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const store = try Store.init(a, std.testing.io, ".", .global);
    const root = try state(a, null);
    try std.testing.expectError(error.ImmutableSystemPrompt, store.plan(root, .null, try std.json.parseFromSliceLeaky(V, a,
        \\{"action":"delete","kind":"prompt","id":"base_system_prompt"}
    , .{})));
    try std.testing.expectError(error.InvalidEntryId, store.plan(root, .null, try std.json.parseFromSliceLeaky(V, a,
        \\{"action":"update","kind":"memory","id":"local:abc"}
    , .{})));
    try std.testing.expectError(error.InvalidPythonSkillReference, store.plan(root, .null, try std.json.parseFromSliceLeaky(V, a,
        \\{"action":"create","kind":"skill","title":"Count","content":"Use count","reference":{"type":"python","import":"my_tools"}}
    , .{})));
}

pub fn agent(a: A, s: anytype, name: S) !?Entry {
    if (!try enabled(a, s.rt.io, s.rt.paths.home_dir)) return null;
    for ([_]Scope{ .local, .global }) |scope| {
        const prefix = try a.print("{s}:", .{@tagName(scope)});
        const id = if (std.mem.startsWith(u8, name, prefix)) name[prefix.len..] else name;
        const store = try Store.forSession(a, s, scope);
        for (try store.entries(.subagent)) |entry| if (eq(id, entry.id)) return entry;
    }
    return null;
}

test "session and user stores separate same-id entries, roles, history and the user-only switch" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const runtime = .{ .io = io, .paths = .{ .home_dir = home } };
    const session = .{ .rt = &runtime, .artifact_dir = try std.fs.path.join(a, &.{ home, "artifacts", "one" }) };
    const other = .{ .rt = &runtime, .artifact_dir = try std.fs.path.join(a, &.{ home, "artifacts", "two" }) };
    const local = try Store.forSession(a, &session, .local);
    const global = try Store.forSession(a, &session, .global);
    const edit = try std.json.parseFromSliceLeaky(V, a,
        \\{"kind":"subagent","id":"reader","action":"create","title":"Reader","content":"Read one document"}
    , .{});
    const proposal = try local.plan(try local.load(), .null, edit);
    try std.testing.expectError(error.InvalidScope, global.apply(proposal));
    try local.apply(proposal);
    try std.testing.expect((try agent(a, &other, "reader")) == null);
    try global.apply(try global.plan(try global.load(), .null, edit));
    try std.testing.expectEqual(Scope.local, (try agent(a, &session, "reader")).?.scope);
    try std.testing.expectEqual(Scope.global, (try agent(a, &session, "global:reader")).?.scope);
    try std.testing.expectEqual(Scope.global, (try agent(a, &other, "reader")).?.scope);
    try std.testing.expect((try agent(a, &other, "local:reader")) == null);
    try std.testing.expect((try global.inverse((try local.history())[0].id)) == null);
    try std.testing.expectError(error.MissingHarnessDirectory, Store.init(a, io, "", .local));
    try fs.atomicWriteFile(a, io, try std.fs.path.join(a, &.{ session.artifact_dir, "settings.json" }), "{\"harnessRefinements\":false}", .fromMode(0o600));
    try std.testing.expect(try enabled(a, io, home));
    try fs.atomicWriteFile(a, io, try std.fs.path.join(a, &.{ home, "settings.json" }), "{\"harnessRefinements\":false}", .fromMode(0o600));
    try std.testing.expect(!try enabled(a, io, home));
    try std.testing.expect((try agent(a, &session, "reader")) == null);
}
