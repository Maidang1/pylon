//! The daemon, rather than a client's Python kernel, owns background drivers.
//! Each attempt gets a fresh session. The admitted spec, event ledger and
//! checkpoint survive a resume. All record transitions hold factory_mutex.
const std = @import("std");
const core = @import("../../core/values.zig");
const fs = @import("../../core/fs.zig");
const Control = @import("../../core/protocol/commands.zig").FactoryControl;
const Runtime = @import("../runtime.zig").Runtime;
const Workspace = @import("../runtime.zig").Workspace;
const Session = @import("../session/session.zig").Session;
const schedulerFor = @import("rlm/runtime_scheduler.zig").forRuntime;
const ledger = @import("factory_ledger.zig");
const S = []const u8;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eq = core.eq;

const State = enum { running, stopping, stopped, failed, paused, done };
const View = struct {
    run_id: S,
    session_id: S = "",
    path: S,
    state: State = .running,
    created_at_ms: i64,
    updated_at_ms: i64 = 0,
    revision: u64 = 0,
    attempt: u32 = 0,
    reason: ?S = null,
    report: Value = .null,
    dependencies: Value = .null,
    spec_id: ?S = null,
    name: ?S = null,
    machine: ?Value = null,
    elapsed_ms: u64 = 0,
    settled: u64 = 0,
    events: ?[]const ledger.Event = null,
    armed: ?bool = null,

    fn newer(_: void, x: View, y: View) bool {
        return x.created_at_ms > y.created_at_ms;
    }
};

const Record = struct {
    view: View,
    workspace: S,
    owner: S,
    params: Value,
    checkpoint: Value = .null,
    fingerprint: S = "",
    spec: ?Value = null,
    // Captured once by the driver. Never put source text in the polling view.
    documents: ?Value = null,
    // Private admission data, indexed by state and local entry/instance.
    // A new attempt replaces the old admission for that instance.
    admissions: Value = .null,
    log: ledger.Ledger = .{},
    notify_parent: bool = false,
    stopped_from_terminal: bool = false,
    // A driver can publish its report before the session finishes retiring.
    // Expose terminal states only once a subsequent resume can be admitted.
    terminal: ?State = null,

    fn public(self: Record) View {
        var result = self.view;
        result.events = self.log.window();
        return result;
    }

    fn save(self: *Record, rt: *Runtime, a: Allocator) !void {
        self.view.revision += 1;
        self.view.updated_at_ms = rt.nowMs();
        try self.persist(rt, a);
    }

    fn persist(self: Record, rt: *Runtime, a: Allocator) !void {
        try fs.atomicWriteFile(a, rt.io, try filePath(rt, a, self.view.run_id), try core.stringify(a, self), .fromMode(0o600));
    }

    /// A driver runs only while its session is loaded; checking must not
    /// reopen an old driver from disk.
    fn driverRef(self: Record, rt: *Runtime) ?@import("../session/manager.zig").SessionManager.LoadedRef {
        var ref = rt.sessions.findLoadedRef(self.view.session_id) orelse return null;
        const id = ref.session.managed_factory_id orelse {
            ref.deinit();
            return null;
        };
        if (!eq(&id, self.view.run_id)) {
            ref.deinit();
            return null;
        }
        return ref;
    }

    fn driver(self: Record, rt: *Runtime) ?*Session {
        var ref = self.driverRef(rt) orelse return null;
        defer ref.deinit();
        return ref.session;
    }

    /// The driver runs here or in another worker process.
    fn driverRunning(self: Record, rt: *Runtime) bool {
        if (self.driver(rt) != null) return true;
        const link = rt.owner_link orelse return false;
        return link.elsewhereFn(link.ctx, self.view.session_id);
    }

    fn visible(self: Record, ws: *Workspace, owner: ?S) bool {
        return eq(self.workspace, ws.canonical_path) and (owner == null or eq(self.owner, owner.?));
    }

    fn read(rt: *Runtime, a: Allocator, id: S) !Record {
        const path = try filePath(rt, a, id);
        const file = std.Io.Dir.cwd().openFile(rt.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return error.UnknownFactoryRun,
            else => return err,
        };
        defer file.close(rt.io);
        var reader = file.reader(rt.io, &.{});
        const data = reader.interface.allocRemaining(a, .unlimited) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            else => return err,
        };
        const rec = try std.json.parseFromSliceLeaky(Record, a, data, .{});
        if (!eq(rec.view.run_id, id)) return error.UnknownFactoryRun;
        return rec;
    }

    fn reconcile(rec: *Record, rt: *Runtime, a: Allocator) !void {
        if (rec.view.state != .running and rec.view.state != .stopping) return;
        if (!rec.driverRunning(rt)) {
            rec.view.state = rec.terminal orelse .stopped;
            if (rec.terminal == null and rec.view.reason == null) rec.view.reason = "Driver exited. Resume to retry unfinished work.";
            try rec.log.append(a, &.{rec.milestone()});
            try rec.save(rt, a);
        }
    }

    fn load(rt: *Runtime, a: Allocator, id: S) !Record {
        var rec = try read(rt, a, id);
        try rec.reconcile(rt, a);
        return rec;
    }

    fn milestone(self: Record) ledger.Event {
        const kind = if (self.view.state == .done) "finished" else @tagName(self.view.state);
        return .{ .kind = "milestone", .milestone = kind, .detail = self.view.reason orelse kind, .attempt = self.view.attempt };
    }
};

/// Run records are shared by every worker process, so transitions hold the
/// runtime's lock and a file lock beside the records directory.
const RecordsLock = struct {
    rt: *Runtime,
    file: ?fs.FileLock,

    fn release(self: RecordsLock) void {
        if (self.file) |f| f.unlock(self.rt.io);
        self.rt.factory_mutex.unlock(self.rt.io);
    }
};

fn lockRecords(rt: *Runtime) RecordsLock {
    rt.factory_mutex.lockUncancelable(rt.io);
    const path = std.fs.path.join(rt.allocator, &.{ rt.store.home_dir, "factory-runs" }) catch return .{ .rt = rt, .file = null };
    defer rt.allocator.free(path);
    const file = fs.FileLock.acquire(rt.allocator, rt.io, path) catch |err| blk: {
        std.log.warn("factory record lock failed: {s}", .{@errorName(err)});
        break :blk null;
    };
    return .{ .rt = rt, .file = file };
}

fn filePath(rt: *Runtime, a: Allocator, id: S) !S {
    if (id.len != 32) return error.InvalidFactoryRunId;
    for (id) |c| if (!std.ascii.isHex(c)) return error.InvalidFactoryRunId;
    return a.print("{s}/factory-runs/{s}.json", .{ rt.store.home_dir, id });
}

fn openRuns(rt: *Runtime, a: Allocator) !?std.Io.Dir {
    const path = try std.fs.path.join(a, &.{ rt.store.home_dir, "factory-runs" });
    return std.Io.Dir.cwd().openDir(rt.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
}

fn runList(rt: *Runtime, a: Allocator, ws: *Workspace, owner: ?S, peek: bool) ![]const View {
    var dir = try openRuns(rt, a) orelse return &.{};
    defer dir.close(rt.io);
    var rows: std.ArrayList(View) = .empty;
    var it = dir.iterate();
    while (try it.next(rt.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        var record = try Record.read(rt, a, std.fs.path.stem(entry.name));
        if (!record.visible(ws, owner)) continue;
        if (peek) {
            if ((record.view.state == .running or record.view.state == .stopping) and record.driver(rt) == null)
                record.view.armed = false;
        } else try record.reconcile(rt, a);
        try rows.append(a, record.public());
    }
    std.mem.sort(View, rows.items, {}, View.newer);
    return rows.items;
}

// Overview crosses session boundaries. Build its display rows here, before
// writing to the client socket. Neither the run view nor its report is safe
// to forward wholesale (even the compact graph has events and guards).
fn arrayItems(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn phase(row: Value) S {
    const name = core.text(row, "status");
    if (eq(name, "active") or eq(name, "resident")) return "running";
    if (eq(name, "failed")) return "error";
    return if (name.len == 0) "pending" else name;
}

const OverviewNode = struct {
    const Entry = struct { status: S, index: ?usize = null };
    const Instance = struct { status: S, index: ?usize = null, entry: ?usize = null, attempt: ?i64 = null, child: ?S = null };
    id: S,
    status: S,
    entries: []const Entry,
    instances: []const Instance,
    running: usize = 0,
    queued: usize = 0,
    attempts: ?i64 = null,
    entriesUsed: ?i64 = null,
    maxEntries: ?i64 = null,
    lifecycle: ?S = null,

    fn project(a: Allocator, def: Value, row: Value, saved: bool) !OverviewNode {
        const used = core.integer(row, "entries_used");
        const history = arrayItems(core.field(row, "history"));
        const entries = try a.alloc(Entry, history.len + @as(usize, @intFromBool(used > 0)));
        var instances: std.ArrayList(Instance) = .empty;
        var node = OverviewNode{ .id = core.text(def, "id"), .status = phase(row), .entries = entries, .instances = &.{} };
        if (!saved) {
            node.lifecycle = core.text(def, "lifecycle");
            node.maxEntries = core.integer(def, "max_entries");
            node.entriesUsed = used;
            node.attempts = 0;
        }
        for (entries, 0..) |*entry, i| {
            const current = if (i < history.len) history[i] else row;
            entry.* = .{ .status = phase(current), .index = if (saved) null else i };
            const expanded = core.field(current, "instances");
            const children: []const Value = if (expanded == .array) arrayItems(expanded) else if (core.field(current, "error") != .null and core.field(current, "attempt") == .null) &.{} else &.{current};
            for (children) |child| {
                var instance = Instance{ .status = phase(child) };
                if (!saved) {
                    instance.index = instances.items.len;
                    instance.entry = i;
                    instance.attempt = core.integer(child, "attempt");
                    node.attempts.? += instance.attempt.?;
                    const id = core.text(child, "id");
                    if (id.len != 0) instance.child = id;
                }
                if (eq(instance.status, "running")) node.running += 1;
                if (eq(instance.status, "pending")) node.queued += 1;
                try instances.append(a, instance);
            }
        }
        node.instances = instances.items;
        return node;
    }
};

const OverviewRecord = struct {
    rec: Record,
    owner_name: S,
    saved: bool,

    fn before(_: void, x: OverviewRecord, y: OverviewRecord) bool {
        if (!eq(x.rec.owner, y.rec.owner)) return std.mem.lessThan(u8, x.rec.owner, y.rec.owner);
        if (x.saved != y.saved) return !x.saved;
        return View.newer({}, x.rec.view, y.rec.view);
    }

    fn project(self: OverviewRecord, a: Allocator) !Value {
        const view = self.rec.view;
        const machine = view.machine orelse .null;
        const defs = arrayItems(core.field(machine, "states"));
        const ids = try a.alloc(struct { id: S }, defs.len);
        const nodes = try a.alloc(OverviewNode, defs.len);
        var running: usize = 0;
        for (defs, 0..) |def, i| {
            ids[i] = .{ .id = core.text(def, "id") };
            nodes[i] = try OverviewNode.project(a, def, core.field(core.field(view.report, "states"), ids[i].id), self.saved);
            running += nodes[i].running;
        }
        const limits = core.field(machine, "run");
        const raw = try core.stringify(a, .{
            .ownerId = self.rec.owner,
            .ownerName = self.owner_name,
            .saved = self.saved,
            .runId = view.run_id,
            .specId = view.spec_id orelse "",
            .state = view.state,
            .name = if (view.name) |name| Value{ .string = name } else Value.null,
            .machine = .{ .states = ids },
            .nodes = nodes,
            .elapsedMs = if (self.saved) null else view.elapsed_ms,
            .usage = .{
                .spawns = core.integer(view.report, "children"),
                .settled = view.settled,
                .running = running,
                .transitionsFired = core.integer(view.report, "transitions"),
                .maxParallel = core.field(limits, "max_parallel"),
                .maxChildren = if (self.saved) null else core.field(limits, "max_children"),
            },
        });
        return std.json.parseFromSliceLeaky(Value, a, raw, .{});
    }
};

fn overview(rt: *Runtime, a: Allocator, ws: *Workspace, caller: S) ![]u8 {
    var records: std.ArrayList(OverviewRecord) = .empty;
    var index = try rt.store.indexSnapshot();
    defer @import("../session/store.zig").freeIndexList(rt.allocator, &index);
    var warnings: std.ArrayList(S) = .empty;
    if (try openRuns(rt, a)) |dir| {
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (try it.next(rt.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const rec = Record.read(rt, a, std.fs.path.stem(entry.name)) catch |err| {
                try warnings.append(a, try a.print("Cannot read a Factory record ({s})", .{@errorName(err)}));
                continue;
            };
            if (rec.owner.len == 0 or !rec.visible(ws, null)) continue;
            switch (rec.view.state) {
                .running, .stopping, .paused => {},
                else => continue,
            }
            const saved = !rec.driverRunning(rt);
            var owner_ref = rt.sessions.findLoadedRef(rec.owner);
            defer if (owner_ref) |*r| r.deinit();
            const name = if (owner_ref) |ref| blk: {
                const s = ref.session;
                if (s.workspace != ws or s.parent != null or s.factory_cli or s.archived.load(.acquire)) continue;
                const title = try s.titleDup();
                defer s.allocator.free(title);
                break :blk try a.dupe(u8, title);
            } else blk: {
                if (saved and rt.nowMs() - rec.view.updated_at_ms > std.time.ms_per_day) continue;
                for (index.items) |e| {
                    if (eq(e.id, rec.owner) and !e.archived and (eq(e.workspace, ws.path) or eq(e.workspace, ws.canonical_path))) break :blk e.title;
                }
                continue;
            };
            try records.append(a, .{ .rec = rec, .owner_name = name, .saved = saved });
        }
    }
    std.mem.sort(OverviewRecord, records.items, {}, OverviewRecord.before);
    const rows = try a.alloc(Value, records.items.len);
    for (records.items, 0..) |rec, i| rows[i] = try rec.project(a);
    return std.json.Stringify.valueAlloc(rt.allocator, .{ .action = "overview", .enabled = true, .owner_session_id = caller, .runs = rows, .warnings = warnings.items }, .{});
}

fn randomId(rt: *Runtime, a: Allocator) !S {
    var bytes: [16]u8 = undefined;
    rt.io.random(&bytes);
    return a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower));
}

fn launch(rt: *Runtime, a: Allocator, ws: *Workspace, parent: ?*Session, rec: *Record, scoped: bool) !void {
    const id = rec.view.run_id;
    const request = try core.stringify(a, .{ .run_id = id, .path = rec.view.path, .workspace = ws.path, .home = rt.paths.home_dir });
    const prompt = try rt.allocator.dupe(u8, try @import("../../core/factory_prompt.zig").prompt(a, request));
    errdefer rt.allocator.free(prompt);
    const title = try a.print("Factory · {s}", .{rec.view.name orelse std.fs.path.basename(rec.view.path)});
    const sid = try a.print("factory-{s}", .{try randomId(rt, a)});
    const mode = if (parent) |s| s.policy().getMode() else .ask;
    const s = try rt.sessions.createRoot(ws, sid, title, mode, true);
    if (scoped) try s.applyLaunch(parent.?.launchOptions());
    if (!s.tryBeginPrompt(false)) return error.SessionBusy;
    errdefer s.end();
    s.managed_factory_id = id[0..32].*;
    errdefer s.managed_factory_id = null;
    rec.view.session_id = s.id;
    rec.view.state = .running;
    rec.terminal = null;
    rec.view.reason = null;
    rec.view.attempt += 1;
    try rec.log.append(a, &.{.{ .kind = if (rec.view.attempt == 1) "started" else "resumed", .attempt = rec.view.attempt }});
    try rec.save(rt, a);
    try rt.tasks.spawn(runThread, .{ s, prompt });
}

fn runThread(s: *Session, prompt: []u8) void {
    @import("loop.zig").runTurnThread(s, prompt, null, false, null, false, null);
    const rt = s.rt;
    schedulerFor(rt).killTree(s);
    const wake = blk: {
        const records = lockRecords(rt);
        defer records.release();
        defer s.managed_factory_id = null;
        break :blk retire(s) catch |err| {
            s.emitError("Factory finalization failed: {s}", .{@errorName(err)});
            return;
        };
    };
    // Starting a parent turn can re-enter Factory control. Release the driver
    // slot and the record lock before allowing the owner to resume the run.
    if (wake) |parent| {
        _ = @import("steering.zig").wakeInbox(parent, .steer) catch |err| {
            parent.emitError("Factory notice queued but wake failed: {s}", .{@errorName(err)});
        };
    }
}

fn notify(s: *Session, a: Allocator, rec: Record, event: ledger.Event) !?*Session {
    if (!rec.notify_parent or rec.owner.len == 0 or s.rt.isStopping()) return null;
    const message = try a.print("[factory-progress run:{s}] {s}: {s}", .{ rec.view.run_id, event.milestone.?, event.detail.? });
    const row: @import("rlm/inbox.zig").Message = .{
        .id = try randomId(s.rt, a),
        .inbox_class = "factory-progress",
        .sender = rec.view.run_id,
        .sender_session_id = s.id,
        .arrived_at_ms = @intCast(s.rt.nowMs()),
        .message = message,
        .wake = .steer,
    };
    // The owner may run in another worker process, which wakes it itself.
    const owner_loaded = blk: {
        var ref = s.rt.sessions.findLoadedRef(rec.owner) orelse break :blk false;
        ref.deinit();
        break :blk true;
    };
    if (!owner_loaded) if (s.rt.owner_link) |link| if (link.elsewhereFn(link.ctx, rec.owner)) {
        _ = try @import("rlm/messaging.zig").deliverRemote(s.rt, a, rec.owner, row, .steer);
        return null;
    };
    const parent = s.rt.sessions.get(rec.owner) orelse return null;
    if (parent.workspace != s.workspace or parent.archived.load(.acquire)) return null;
    try @import("rlm/inbox.zig").append(parent, null, row);
    return parent;
}

fn retire(s: *Session) !?*Session {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = try active(s, a);
    if (rec.terminal) |state| {
        rec.view.state = state;
    } else if (rec.view.state == .stopping or s.isCancelled()) {
        rec.view.state = .stopped;
        if (rec.view.reason == null) rec.view.reason = "Driver interrupted. Resume to retry unfinished work.";
    } else if (rec.view.state == .running) {
        rec.view.state = .failed;
        rec.view.reason = "Driver ended without a report. Inspect the driver session.";
    } else return null;
    var event = rec.milestone();
    const parent = notify(s, a, rec, event) catch |err| blk: {
        s.emitError("Factory notification failed: {s}", .{@errorName(err)});
        break :blk null;
    };
    if (parent != null) event.stage = .shown;
    try rec.log.append(a, &.{event});
    try rec.save(s.rt, a);
    return parent;
}

fn active(s: *Session, a: Allocator) !Record {
    const id = s.managed_factory_id orelse return error.NotFactoryDriver;
    const rec = try Record.load(s.rt, a, &id);
    if (rec.driver(s.rt) != s) return error.NotFactoryDriver;
    return rec;
}

pub fn restore(s: *Session) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const records = lockRecords(s.rt);
    defer records.release();
    const rec = try active(s, arena.allocator());
    return std.json.Stringify.valueAlloc(s.allocator, .{
        .params = rec.params,
        .checkpoint = rec.checkpoint,
        .fingerprint = rec.fingerprint,
        .spec = rec.spec,
    }, .{});
}

// The report retains handles and settle results, but the scheduler owns the
// rendered prompt. Take it from the actual child while that handle is live.
// No lookup by client-supplied path, task id or session id is involved.
fn captureAdmission(s: *Session, a: Allocator, rec: *Record, event: ledger.Event) !void {
    const node = event.node orelse return;
    const entry = event.entry orelse return;
    const index = event.instance orelse return;
    const python = eq(event.kind, "python_started");
    const settled = eq(event.kind, "settled");
    if (!python and !settled and !eq(event.kind, "spawned")) return;
    const key = try a.print("{d}:{d}", .{ entry, index });
    if (rec.admissions == .null) rec.admissions = .{ .object = .empty };
    const slot = try rec.admissions.object.getOrPut(a, node);
    if (!slot.found_existing) slot.value_ptr.* = .{ .object = .empty };
    const items = &slot.value_ptr.object;
    if (settled) {
        const item = items.getPtr(key) orelse return;
        const child = core.text(item.*, "child");
        if (child.len == 0) return;
        const raw = schedulerFor(s.rt).statusJson(s, child) catch |err| switch (err) {
            error.UnknownTask => return,
            else => return err,
        };
        defer s.allocator.free(raw);
        const status = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        if (core.boolean(status, "settled") and eq(core.text(status, "session_id"), core.text(item.*, "session_id")))
            try item.object.put(a, "duration_ms", core.field(status, "duration_ms"));
        return;
    }
    var item = Value{ .object = .empty };
    if (python) {
        // The driver passes params overlaid with the current bound inputs.
        var values = Value{ .object = .empty };
        const bound = core.field(core.field(rec.checkpoint, "bindings"), node);
        for ([_]Value{ core.field(rec.checkpoint, "params"), bound }) |src| {
            if (src != .object) continue;
            var it = src.object.iterator();
            while (it.next()) |kv| try values.object.put(a, kv.key_ptr.*, kv.value_ptr.*);
        }
        try item.object.put(a, "prompt", .{ .string = "" });
        try item.object.put(a, "inputs", values);
    } else {
        const id = event.child_id orelse return;
        const scheduler = schedulerFor(s.rt);
        for (try scheduler.familySnapshot(a, s)) |member| {
            if (member.role != .child or !eq(member.task_id orelse "", id)) continue;
            const child = member.session orelse continue;
            const raw = try scheduler.factoryContext(child);
            defer s.allocator.free(raw);
            const context = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
            try item.object.put(a, "child", .{ .string = id });
            try item.object.put(a, "session_id", .{ .string = child.id });
            try item.object.put(a, "session_dir", .{ .string = child.artifact_dir });
            try item.object.put(a, "child_name", .{ .string = member.name });
            try item.object.put(a, "prompt", .{ .string = member.task });
            try item.object.put(a, "inputs", core.field(context, "inputs"));
            break;
        } else return;
    }
    try items.put(a, key, item);
}

pub fn progress(s: *Session, args: std.json.ObjectMap) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const records = lockRecords(s.rt);
    defer records.release();
    var rec = try active(s, arena.allocator());
    if (rec.view.state != .running or rec.terminal != null) return error.FactoryRunStopping;
    rec.view.report = args.get("report") orelse return error.MissingArgument;
    rec.view.dependencies = args.get("dependencies") orelse return error.MissingArgument;
    rec.checkpoint = args.get("checkpoint") orelse return error.MissingArgument;
    rec.fingerprint = core.text(.{ .object = args }, "fingerprint");
    if (args.get("machine")) |machine| rec.view.machine = machine;
    if (rec.documents == null) rec.documents = args.get("documents");
    if (rec.view.spec_id == null) rec.view.spec_id = core.text(rec.view.report, "name");
    if (args.get("elapsed_ms")) |ms| rec.view.elapsed_ms = try std.json.parseFromValueLeaky(u64, arena.allocator(), ms, .{});
    if (args.get("events")) |batch| {
        const events = try std.json.parseFromValueLeaky([]ledger.Event, arena.allocator(), batch, .{});
        for (events) |event| {
            if (eq(event.kind, "settled")) rec.view.settled += 1;
            try captureAdmission(s, arena.allocator(), &rec, event);
        }
        try rec.log.append(arena.allocator(), events);
    }
    try rec.save(s.rt, arena.allocator());
}

pub fn finish(s: *Session, report: Value) !void {
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const records = lockRecords(s.rt);
    defer records.release();
    if (s.managed_factory_id == null) return;
    var rec = try active(s, arena.allocator());
    if (rec.view.state != .running or rec.terminal != null) return;
    const status = core.text(report, "status");
    rec.terminal = if (eq(status, "done")) .done else if (eq(status, "budget_exceeded") or eq(status, "paused")) .paused else .failed;
    const reason = core.text(report, "reason");
    if (reason.len != 0) rec.view.reason = reason;
    rec.view.report = report;
    try rec.save(s.rt, arena.allocator());
}

pub fn fromKernel(s: *Session, args: std.json.ObjectMap) ![]u8 {
    const input = Value{ .object = args };
    const action = core.text(input, "action");
    // A child resolving a foreground library name has no parent registry.
    if (eq(action, "spec_get") and (s.parent != null or s.factory_cli)) return s.allocator.dupe(u8, "null");
    if (s.parent != null or s.factory_cli) return error.FactoryRequiresRootSession;
    var arena = std.heap.ArenaAllocator.init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (std.mem.startsWith(u8, action, "spec_")) {
        const records = lockRecords(s.rt);
        defer records.release();
        return @import("factory_registry.zig").call(s, a, input, try enabledSetting(s.rt, a));
    }
    const request = try std.json.parseFromValueLeaky(Control, a, input, .{ .ignore_unknown_fields = true });
    const options = try std.json.parseFromValueLeaky(KernelOptions, a, input, .{ .ignore_unknown_fields = true });
    return manage(s.rt, s.workspace, s, true, request, options);
}

const KernelOptions = struct {
    name: ?S = null,
    spec: ?Value = null,
    machine: ?Value = null,
    reason: ?S = null,
};

pub fn control(rt: *Runtime, ws: *Workspace, caller: ?*Session, kernel: bool, request: Control) anyerror![]u8 {
    return manage(rt, ws, caller, kernel, request, .{});
}

fn enabledSetting(rt: *Runtime, a: Allocator) !bool {
    const flag = try std.fs.path.join(a, &.{ rt.paths.home_dir, "factory-tui.enabled" });
    const setting = std.Io.Dir.cwd().readFileAlloc(rt.io, flag, a, .limited(64)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    return eq(std.mem.trim(u8, setting, " \r\n\t"), "on");
}

extern "c" fn fnmatch(pattern: [*:0]const u8, string: [*:0]const u8, flags: c_int) c_int;

// Match the user-only model_routing.zig policy (settings override config,
// case-insensitive globs on provider/id or id). Child resolution checks the
// provider and catalog but does not itself enforce this selection policy.
fn checkDeclaredModel(s: *Session, a: Allocator, provider: S, id: S) !void {
    var list: Value = .null;
    for ([_]S{ "config.json", "settings.json" }) |name| {
        const path = try std.fs.path.join(a, &.{ s.rt.paths.home_dir, name });
        const raw = std.Io.Dir.cwd().readFileAlloc(s.rt.io, path, a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const doc = try std.json.parseFromSliceLeaky(Value, a, raw, .{});
        if (doc == .object) list = doc.object.get("allowedModels") orelse list;
    }
    if (list == .null) return;
    const full = try a.print("{s}/{s}", .{ provider, id });
    if (std.mem.indexOfScalar(u8, full, 0) != null) return error.ModelNotAllowed;
    const selector = try a.dupeSentinel(u8, try std.ascii.allocLowerString(a, full), 0);
    for (arrayItems(list)) |entry| {
        if (entry != .string or std.mem.indexOfScalar(u8, entry.string, 0) != null) continue;
        const pattern = try a.dupeSentinel(u8, try std.ascii.allocLowerString(a, @import("../../core/text.zig").trim(entry.string)), 0);
        if (fnmatch(pattern, selector, 0) == 0 or fnmatch(pattern, selector[provider.len + 1 ..], 0) == 0) return;
    }
    return error.ModelNotAllowed;
}

// Capture only the owner's registered definition under the registry lock.
// Model resolution may refresh credentials or consult the configured provider,
// so never hold the record lock while preflighting a launch.
fn registeredSpec(s: *Session, a: Allocator, request: Control) !Value {
    const id = request.spec_id orelse return error.MissingFactorySpecId;
    const digest = request.spec_digest orelse return error.InvalidFactorySpec;
    var lookup = Value{ .object = .empty };
    try lookup.object.put(a, "action", .{ .string = "spec_get" });
    try lookup.object.put(a, "id", .{ .string = id });
    const raw = blk: {
        const records = lockRecords(s.rt);
        defer records.release();
        if (!try enabledSetting(s.rt, a)) return error.FactoryDisabled;
        break :blk try @import("factory_registry.zig").call(s, a, lookup, true);
    };
    defer s.allocator.free(raw);
    const entry = try std.json.parseFromSliceLeaky(Value, a, raw, .{ .allocate = .alloc_always });
    if (entry == .null) return error.UnknownFactorySpec;
    const args = core.field(entry, "arguments");
    if (!eq(digest, try Control.specDigest(a, args))) return error.FactorySpecChanged;
    const machine = core.field(args, "machine");
    const spec = if (machine == .null) core.field(args, "dag") else machine;
    const states = core.field(spec, if (machine == .null) "nodes" else "states");
    if (states != .array) return error.InvalidFactorySpec;
    for (states.array.items) |state| {
        const agent = core.field(state, "subagent");
        if (agent == .string) return error.UnresolvedFactorySubagent;
        const model = core.text(agent, "model");
        if (model.len == 0) continue;
        var settings = try s.llmSnapshot();
        defer settings.deinit(s.allocator);
        if (!settings.config().hasCredential()) return error.MissingModelCredential;
        // Qualify non-default short names too, so the normal child resolver
        // checks them against the authenticated provider's catalog.
        const selector = if (std.mem.indexOfScalar(u8, model, '/') != null or eq(model, settings.model) or eq(model, settings.subagent_model))
            model
        else
            try a.print("{s}/{s}", .{ settings.providerId(), model });
        const resolved = try @import("rlm/child_options.zig").resolve(a, s, settings, selector, agent.object);
        try checkDeclaredModel(s, a, resolved.profile, resolved.model);
    }
    return spec;
}

fn manage(rt: *Runtime, ws: *Workspace, caller: ?*Session, kernel: bool, request: Control, options: KernelOptions) anyerror![]u8 {
    var arena = std.heap.ArenaAllocator.init(rt.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scoped = request.owner_session_id != null;
    const mutation = request.action == .run or request.action == .stop or request.action == .@"resume";
    if (request.owner_session_id) |claimed| {
        const attached = caller orelse return error.FactoryRequiresRootSession;
        if (kernel or attached.workspace != ws or !eq(attached.id, claimed)) return error.UnknownFactoryRun;
        if (attached.parent != null or attached.factory_cli or attached.archived.load(.acquire)) return error.FactoryRequiresRootSession;
        if (request.path != null or request.params != null) return error.InvalidFactoryRequest;
        switch (request.action) {
            .runs, .graph, .status, .files, .node, .peek => {},
            .run => if (request.run_id != null) return error.InvalidFactoryRequest,
            .stop, .@"resume" => if (request.spec_id != null) return error.InvalidFactoryRequest,
            .overview => if (request.spec_id != null or request.run_id != null) return error.InvalidFactoryRequest,
            else => return error.InvalidFactoryRequest,
        }
        if (mutation and !attached.kernel.isAlive()) return error.KernelNotRunning;
    } else if (request.action == .run or request.action == .overview) return error.FactoryRequiresRootSession;
    const registered = if (request.action == .run) try registeredSpec(caller.?, a, request) else null;
    const owner = if (kernel) caller.?.id else request.owner_session_id;
    var stop: ?*Session = null;
    // Interrupt can wait on a Python RPC, so it must run outside the record lock.
    defer if (stop) |s| {
        s.interrupt();
        schedulerFor(rt).killTree(s);
    };
    const records = lockRecords(rt);
    defer records.release();
    var enabled = try enabledSetting(rt, a);
    if (scoped and !enabled and (mutation or request.action == .overview)) return error.FactoryDisabled;
    if (kernel and !enabled and (request.action == .start or request.action == .@"resume")) return error.FactoryDisabled;
    var single: [1]View = undefined;
    var rows: []const View = &single;
    switch (request.action) {
        .overview => return overview(rt, a, ws, owner.?),
        .node => {
            if (kernel or owner == null or request.path != null or request.params != null) return error.InvalidFactoryNodeRequest;
            if (!enabled) return error.FactoryDisabled;
            const id = request.run_id orelse return error.MissingFactoryRunId;
            const node = request.spec_id orelse return error.MissingFactorySpecId;
            const rec = try Record.read(rt, a, id);
            if (!rec.visible(ws, owner)) return error.UnknownFactoryRun;
            const states = core.field(rec.view.machine orelse .null, "states");
            var definition: Value = .null;
            if (states == .array) for (states.array.items) |state| {
                if (eq(core.text(state, "id"), node)) {
                    definition = state;
                    break;
                }
            };
            return std.json.Stringify.valueAlloc(rt.allocator, .{ .action = "node", .enabled = enabled, .owner_session_id = owner, .runs = .{.{
                .run_id = id,
                .spec_id = rec.view.spec_id,
                .name = rec.view.name,
                .definition = definition,
                .state = core.field(core.field(rec.view.report, "states"), node),
                .admissions = core.field(rec.admissions, node),
            }} }, .{});
        },
        .files => {
            // A TUI lookup only reads a known record. Do not reconcile a
            // retired driver, visit the workspace or open an output as a path.
            if (kernel or request.path != null or request.params != null) return error.InvalidFactoryFilesRequest;
            const id = request.run_id orelse return error.MissingFactoryRunId;
            const rec = try Record.read(rt, a, id);
            if (!rec.visible(ws, owner)) return error.UnknownFactoryRun;
            const docs = rec.documents orelse Value.null;
            return std.json.Stringify.valueAlloc(rt.allocator, .{ .action = "files", .enabled = enabled, .owner_session_id = owner, .runs = .{.{
                .run_id = id,
                .files = core.field(docs, "files"),
                .state_files = core.field(docs, "state_files"),
            }} }, .{ .emit_null_optional_fields = false });
        },
        .enable, .disable => {
            if (kernel) return error.UserSetting;
            const flag = try std.fs.path.join(a, &.{ rt.paths.home_dir, "factory-tui.enabled" });
            enabled = request.action == .enable;
            if (!enabled) {
                var snapshot = try rt.sessions.loadedSnapshot(a);
                defer snapshot.deinit(a);
                for (snapshot.items) |s| {
                    if (s.managed_factory_id != null or (s.factory_cli and s.isBusy())) return error.StopActiveFactoryRunsFirst;
                }
            }
            try fs.atomicWriteFile(a, rt.io, flag, if (enabled) "on\n" else "off\n", .fromMode(0o600));
            rows = &.{};
        },
        .runs, .peek => {
            if (request.action == .peek and (kernel or owner == null or request.run_id != null or request.spec_id != null))
                return error.InvalidFactoryPeekRequest;
            rows = try runList(rt, a, ws, owner, request.action == .peek);
        },
        .start, .run => {
            const path = (if (scoped) request.spec_id else request.path) orelse return error.MissingFactoryPath;
            const definition = registered orelse options.spec;
            if (path.len == 0) return error.MissingFactoryPath;
            if (request.params) |params| if (params != .object) return error.InvalidParams;
            if (options.spec) |spec| if (spec != .object or request.params != null) return error.InvalidFactorySpec;
            var rec: Record = .{
                .view = .{
                    .run_id = try randomId(rt, a),
                    .path = path,
                    .created_at_ms = rt.nowMs(),
                    .name = options.name,
                    .spec_id = if (definition != null) path else null,
                    .machine = options.machine,
                },
                .owner = if (caller) |s| s.id else "",
                .workspace = ws.canonical_path,
                .params = request.params orelse .null,
                .notify_parent = kernel,
                .spec = definition,
            };
            try launch(rt, a, ws, caller, &rec, scoped);
            single[0] = rec.public();
        },
        else => {
            var rec = try Record.read(rt, a, request.run_id orelse return error.MissingFactoryRunId);
            if (!rec.visible(ws, owner)) return error.UnknownFactoryRun;
            try rec.reconcile(rt, a);
            switch (request.action) {
                .status => if (kernel and rec.log.deliver()) {
                    // Reading a ledger doesn't count as a graph revision.
                    try rec.persist(rt, a);
                },
                .stop => {
                    if (scoped and rec.view.state == .running and rec.terminal != null) return error.FactoryRunStopping;
                    if (rec.view.state == .running and rec.terminal == null) {
                        stop = rec.driver(rt) orelse {
                            // The worker process running the driver stops it.
                            if (rt.owner_link) |link| if (link.elsewhereFn(link.ctx, rec.view.session_id)) {
                                @import("../session/ownership.zig").noteRoot(rec.view.session_id);
                                return error.SessionOwnedElsewhere;
                            };
                            return error.FactoryDriverExited;
                        };
                        rec.view.state = .stopping;
                        rec.view.reason = options.reason orelse "Stopped by user";
                        try rec.log.append(a, &.{.{ .kind = "interrupt", .detail = rec.view.reason, .attempt = rec.view.attempt }});
                        try rec.save(rt, a);
                    } else if (scoped and (rec.view.state == .paused or rec.view.state == .done or rec.view.state == .failed)) {
                        rec.stopped_from_terminal = rec.view.state != .paused;
                        rec.view.state = .stopped;
                        rec.view.reason = "Stopped by user";
                        try rec.log.append(a, &.{rec.milestone()});
                        try rec.save(rt, a);
                    }
                },
                .@"resume" => {
                    if (rec.view.state == .done or rec.stopped_from_terminal) return error.FactoryRunComplete;
                    if (scoped and rec.view.state != .paused and rec.view.state != .stopped) return error.FactoryRunNotResumable;
                    if (rec.driver(rt) != null) return error.FactoryRunActive;
                    var previous_ref = rt.sessions.findLoadedRef(rec.view.session_id);
                    defer if (previous_ref) |*r| r.deinit();
                    if (previous_ref) |ref| {
                        if (schedulerFor(rt).hasLiveWorkers(ref.session)) return error.FactoryRunStopping;
                    } else if (rt.owner_link) |link| {
                        // The previous driver's worker checks its workers and resumes there.
                        if (link.elsewhereFn(link.ctx, rec.view.session_id)) {
                            @import("../session/ownership.zig").noteRoot(rec.view.session_id);
                            return error.SessionOwnedElsewhere;
                        }
                    }
                    try launch(rt, a, ws, caller, &rec, scoped);
                },
                else => {},
            }
            single[0] = rec.public();
        },
    }
    return std.json.Stringify.valueAlloc(rt.allocator, .{ .action = @tagName(request.action), .enabled = enabled, .owner_session_id = request.owner_session_id, .runs = rows }, .{ .emit_null_optional_fields = false });
}

test {
    _ = ledger;
}

test "Factory files serves only the saved workspace snapshot without retiring the driver" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var rt: Runtime = undefined;
    try @import("../composition.zig").init(&rt, t.allocator, t.io, .{ .home_dir = dir, .workspace = dir, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const ws = try rt.workspace(dir);
    const id = try randomId(&rt, a);
    var rec: Record = .{
        .view = .{ .run_id = id, .session_id = "retired", .path = "removed-machine", .created_at_ms = rt.nowMs() },
        .workspace = ws.canonical_path,
        .owner = "owner",
        .params = .null,
        .documents = try std.json.parseFromSliceLeaky(Value, a,
            \\{"files":[{"path":"module.py","text":"frozen text"}],"state_files":[{"state":"test","paths":["module.py"]}]}
        , .{}),
    };
    try rec.save(&rt, a);
    const req = Control{ .action = .files, .run_id = id };
    const bytes = try control(&rt, ws, null, false, req);
    defer t.allocator.free(bytes);
    try t.expect(std.mem.indexOf(u8, bytes, "frozen text") != null);
    try t.expect(std.mem.indexOf(u8, bytes, "removed-machine") == null);
    try t.expect(std.mem.indexOf(u8, try core.stringify(a, rec.public()), "frozen text") == null);
    const after = try Record.read(&rt, a, id);
    try t.expectEqual(.running, after.view.state);
    try t.expectEqual(rec.view.revision, after.view.revision);
    const owner = try rt.sessions.create(ws, rec.owner, "", .full_access);
    const scoped: Control = .{ .action = .node, .run_id = id, .spec_id = "test", .owner_session_id = owner.id };
    try t.expectError(error.FactoryRequiresRootSession, control(&rt, ws, null, false, scoped));
    try t.expectError(error.FactoryDisabled, control(&rt, ws, owner, false, scoped));
    t.allocator.free(try control(&rt, ws, owner, false, .{ .action = .enable }));
    const other = try rt.sessions.create(ws, "other", "", .ask);
    try t.expectError(error.UnknownFactoryRun, control(&rt, ws, other, false, scoped));
    try t.expectError(error.UnknownFactoryRun, control(&rt, ws, other, false, .{
        .action = .node,
        .run_id = id,
        .spec_id = "test",
        .owner_session_id = other.id,
    }));
    const peek = try control(&rt, ws, owner, false, .{ .action = .peek, .owner_session_id = owner.id });
    defer t.allocator.free(peek);
    const listed = try std.json.parseFromSliceLeaky(Value, a, peek, .{});
    const row = core.field(listed, "runs").array.items[0];
    try t.expectEqual(false, core.field(row, "armed").bool);
    try t.expectEqualStrings("running", core.text(row, "state"));
    try t.expectEqual(rec.view.revision, (try Record.read(&rt, a, id)).view.revision);
    try t.expectError(error.InvalidFactoryFilesRequest, control(&rt, ws, owner, true, req));
    try t.expectError(error.InvalidFactoryRunId, control(&rt, ws, null, false, .{ .action = .files, .run_id = "../outside" }));
    try t.expectError(error.InvalidFactoryFilesRequest, control(&rt, ws, null, false, .{ .action = .files, .run_id = id, .path = "../another" }));
    try t.expectError(error.InvalidFactoryFilesRequest, control(&rt, ws, null, false, .{ .action = .files, .run_id = id, .params = .null }));
    rec.workspace = "somewhere else";
    try rec.save(&rt, a);
    try t.expectError(error.UnknownFactoryRun, control(&rt, ws, null, false, req));
}

test "factory registry is opt-in and local, restore and terminal publication keep independent lifetimes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var rt: Runtime = undefined;
    try @import("../composition.zig").init(&rt, t.allocator, t.io, .{ .home_dir = dir, .workspace = dir, .python_script = "" }, .{ .base_url = "", .api_key = "", .model = "" });
    defer rt.deinit();
    const ws = try rt.workspace(dir);
    const root = try rt.sessions.create(ws, "owner", "", .full_access);
    const other = try rt.sessions.create(ws, "other", "", .ask);
    const create = try std.json.parseFromSliceLeaky(Value, a,
        \\{"action":"spec_create","id":"demo","entry":{"kind":"factory","id":"demo","arguments":{"dag":{"nodes":[{"id":"first","subagent":{"prompt":"Test"}}]}}}}
    , .{});
    const get = try std.json.parseFromSliceLeaky(Value, a,
        \\{"action":"spec_get","id":"demo"}
    , .{});
    try t.expectError(error.FactoryDisabled, fromKernel(root, create.object));
    t.allocator.free(try control(&rt, ws, root, false, .{ .action = .enable }));
    const stored = try fromKernel(root, create.object);
    defer t.allocator.free(stored);
    try t.expectError(error.FactorySpecExists, fromKernel(root, create.object));
    const read = try fromKernel(root, get.object);
    defer t.allocator.free(read);
    try t.expectEqualStrings(stored, read);
    const hidden = try fromKernel(other, get.object);
    defer t.allocator.free(hidden);
    try t.expectEqualStrings("null", hidden);

    const driver = try rt.sessions.createRoot(ws, "driver", "Test", .full_access, true);
    const id = try randomId(&rt, a);
    driver.managed_factory_id = id[0..32].*;
    var rec: Record = .{
        .view = .{ .run_id = id, .session_id = driver.id, .path = "demo", .created_at_ms = rt.nowMs(), .attempt = 1 },
        .workspace = ws.canonical_path,
        .owner = root.id,
        .params = .null,
        .notify_parent = true,
        .spec = core.field(core.field(core.field(create, "entry"), "arguments"), "dag"),
    };
    try rec.save(&rt, a);
    const batch = try std.json.parseFromSliceLeaky(Value, a,
        \\{"report":{"status":"running"},"dependencies":{},"fingerprint":"abc","checkpoint":{"children":1},"events":[{"kind":"settled","node":"first"},{"kind":"answer_captured","answer":"yes"}]}
    , .{});
    try progress(driver, batch.object);
    const recovery = try restore(driver);
    defer t.allocator.free(recovery);
    const restored = try std.json.parseFromSliceLeaky(Value, a, recovery, .{});
    try t.expectEqualStrings("abc", core.text(restored, "fingerprint"));
    try t.expectEqual(1, core.integer(core.field(restored, "checkpoint"), "children"));
    try t.expect(core.field(core.field(restored, "spec"), "nodes") == .array);
    try finish(driver, try std.json.parseFromSliceLeaky(Value, a, "{\"status\":\"done\"}", .{}));
    try t.expectEqual(State.running, (try Record.load(&rt, a, id)).view.state);
    try t.expectError(error.FactoryRunStopping, progress(driver, batch.object));
    try t.expectEqual(root, (try retire(driver)).?);
    driver.managed_factory_id = null;
    const done = try Record.load(&rt, a, id);
    try t.expectEqual(State.done, done.view.state);
    try t.expectEqual(1, done.view.settled);
    try t.expectEqual(.arrived, done.log.events[1].stage);
    try t.expectEqual(.shown, done.log.events[2].stage);
    try t.expectError(error.UnknownFactoryRun, control(&rt, ws, other, true, .{ .action = .status, .run_id = id }));
    t.allocator.free(try control(&rt, ws, root, true, .{ .action = .status, .run_id = id }));
    const seen = try Record.load(&rt, a, id);
    try t.expectEqual(.delivered, seen.log.events[1].stage);
    try t.expectEqual(.shown, seen.log.events[2].stage);
    try t.expectEqual(done.view.revision, seen.view.revision);
    const mail = try std.Io.Dir.cwd().readFileAlloc(t.io, try std.fs.path.join(a, &.{ root.artifact_dir, "inbox.json" }), a, .unlimited);
    try t.expect(std.mem.indexOf(u8, mail, "[factory-progress run:") != null);
}
