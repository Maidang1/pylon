//! Compact owner-local indexes shared by the offline CLI and the daemon.
//! Every operation borrows a short-lived arena. Reads never create state.
const std = @import("std");
const fs = @import("fs.zig");
const process = @import("process.zig");
const String = []const u8;
const cwd = std.Io.Dir.cwd();

pub const Scope = enum { project, personal };
pub const scopes = [_]Scope{ .project, .personal };
pub const Source = struct {
    kind: enum { cli, user_convention, user_preference, assistant_report, verified_gate },
    session_id: ?String = null,
    turn_id: ?u64 = null,
};

pub const Entry = struct {
    id: String,
    text: String,
    source: Source,
    ts_ms: i64,
    revision: ?String,
};

pub const Index = struct {
    enabled: bool = false,
    auto: bool = false,
    // A queued extraction must not undo forget, even after re-enabling.
    generation: u64 = 0,
    entries: []Entry = &.{},
};

pub const Match = struct {
    scope: Scope,
    entry: Entry,
    score: usize,
    stale: bool,
};

pub const Store = struct {
    a: std.mem.Allocator,
    io: std.Io,
    home: String,
    /// Canonical path, also used as the project identity outside Git.
    workspace: String,

    fn path(self: Store, scope: Scope) !String {
        const name = switch (scope) {
            .personal => "personal.json",
            .project => blk: {
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(self.workspace, &digest, .{});
                break :blk try self.a.print("project-{s}.json", .{std.fmt.bytesToHex(digest[0..16].*, .lower)});
            },
        };
        return std.fs.path.join(self.a, &.{ self.home, "memories", name });
    }

    pub fn read(self: Store, scope: Scope) !Index {
        const raw = cwd.readFileAlloc(self.io, try self.path(scope), self.a, .limited(512 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        return std.json.parseFromSliceLeaky(Index, self.a, raw, .{});
    }

    fn lock(self: Store) !std.Io.File {
        const dir = try std.fs.path.join(self.a, &.{ self.home, "memories" });
        _ = try cwd.createDirPathStatus(self.io, dir, .fromMode(0o700));
        return cwd.openFile(self.io, dir, .{ .allow_directory = true, .lock = .exclusive });
    }

    fn write(self: Store, scope: Scope, index: Index) !void {
        const json = try std.json.Stringify.valueAlloc(self.a, index, .{});
        try fs.atomicWriteFile(self.a, self.io, try self.path(scope), json, .fromMode(0o600));
    }

    pub fn configure(self: Store, scope: Scope, enabled: bool, auto: bool) !void {
        const guard = try self.lock();
        defer guard.close(self.io);
        var index = try self.read(scope);
        index.enabled = enabled;
        index.auto = enabled and auto;
        index.generation += 1;
        try self.write(scope, index);
    }

    pub fn forget(self: Store, scope: Scope, id: String) !void {
        const guard = try self.lock();
        defer guard.close(self.io);
        var index = try self.read(scope);
        var keep: usize = 0;
        const all = std.mem.eql(u8, id, "all");
        for (index.entries) |entry| {
            if (all or std.mem.eql(u8, id, entry.id)) continue;
            index.entries[keep] = entry;
            keep += 1;
        }
        if (!all and keep == index.entries.len) return error.MemoryNotFound;
        index.entries = index.entries[0..keep];
        index.generation += 1;
        try self.write(scope, index);
    }

    fn revision(self: Store) ?String {
        const result = process.run(self.a, self.io, .{
            .argv = &.{ "git", "rev-parse", "--verify", "HEAD" },
            .cwd = self.workspace,
            .token = null,
            .timeout_ms = 1000,
            .max_output = 128,
        }) catch return null;
        const sha = std.mem.trim(u8, result.stdout, "\r\n ");
        if (result.exit_code != 0 or (sha.len != 40 and sha.len != 64) or std.mem.findNone(u8, sha, "0123456789abcdef") != null) return null;
        return sha;
    }

    /// Automatic writers pass the generation sampled before scheduling.
    pub fn add(self: Store, scope: Scope, text: String, source: Source, generation: ?u64) !void {
        if (text.len == 0 or text.len > 384 or !std.unicode.utf8ValidateSlice(text)) return error.InvalidMemory;
        for (text) |c| if (std.ascii.isControl(c)) return error.InvalidMemory;
        if (looksSensitive(text)) return error.SensitiveMemory;

        const guard = try self.lock();
        defer guard.close(self.io);
        var index = try self.read(scope);
        if (generation) |expected| {
            if (!index.auto or index.generation != expected) return;
        }
        if (!index.enabled) return error.MemoryDisabled;
        var bytes: [8]u8 = undefined;
        self.io.random(&bytes);
        var entry: Entry = .{
            .id = try self.a.dupe(u8, &std.fmt.bytesToHex(bytes, .lower)),
            .text = text,
            .source = source,
            .ts_ms = std.Io.Clock.real.now(self.io).toMilliseconds(),
            .revision = if (scope == .project) self.revision() else null,
        };
        for (index.entries) |*old| {
            if (!std.ascii.eqlIgnoreCase(old.text, text)) continue;
            if (generation != null and old.source.kind == .cli) return;
            entry.id = old.id;
            old.* = entry;
            return self.write(scope, index);
        }
        if (index.entries.len >= 128) return error.MemoryFull;
        const entries = try self.a.alloc(Entry, index.entries.len + 1);
        @memcpy(entries[0..index.entries.len], index.entries);
        entries[index.entries.len] = entry;
        index.entries = entries;
        try self.write(scope, index);
    }

    pub fn search(self: Store, query: String, limit: usize) ![]const Match {
        const terms = keywords(query);
        if (terms.len == 0 or limit == 0) return &.{};
        const now = std.Io.Clock.real.now(self.io).toMilliseconds();
        var hits: std.ArrayList(Match) = .empty;
        for (scopes) |scope| {
            const index = try self.read(scope);
            if (!index.enabled) continue;
            var head: ?String = null;
            var checked = false;
            for (index.entries) |entry| {
                const words = keywords(entry.text);
                var score: usize = 0;
                for (terms.items[0..terms.len]) |word| {
                    if (words.contains(word)) score += 1;
                }
                if (score == 0) continue;
                if (scope == .project and !checked) {
                    head = self.revision();
                    checked = true;
                }
                const changed = scope == .project and !std.mem.eql(u8, entry.revision orelse "", head orelse "");
                try hits.append(self.a, .{
                    .scope = scope,
                    .entry = entry,
                    .score = score,
                    .stale = changed or now - entry.ts_ms > 30 * std.time.ms_per_day,
                });
            }
        }
        std.mem.sort(Match, hits.items, {}, struct {
            fn better(_: void, x: Match, y: Match) bool {
                if (x.score != y.score) return x.score > y.score;
                if (x.stale != y.stale) return !x.stale;
                return x.entry.ts_ms > y.entry.ts_ms;
            }
        }.better);
        return hits.items[0..@min(limit, hits.items.len)];
    }
};

/// Explicit CLI notes are free text. Refuse likely credentials rather than
/// silently saving a redacted or incomplete instruction.
pub fn looksSensitive(text: String) bool {
    for ([_]String{ "password", "passwd", "secret", "api_key", "api-key", "api key", "apikey", "authorization", "bearer ", "token", "cookie", "private key", "sk-", "ghp_", "github_pat_", "xoxb-", "AKIA", "://", "密钥", "密码", "令牌" }) |marker| {
        if (std.ascii.findIgnoreCase(text, marker) != null) return true;
    }
    var run: usize = 0;
    for (text) |c| {
        run = if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') run + 1 else 0;
        if (run >= 32) return true;
    }
    return false;
}

const Terms = struct {
    items: [48]String = undefined,
    len: usize = 0,

    fn contains(self: *const Terms, word: String) bool {
        for (self.items[0..self.len]) |old| if (std.ascii.eqlIgnoreCase(word, old)) return true;
        return false;
    }

    fn insert(self: *Terms, word: String) void {
        if (self.len == self.items.len or word.len < 2 or word.len > 64) return;
        for ([_]String{ "a", "an", "to", "in", "on", "of", "it", "is", "at", "my", "me", "we", "as", "do", "or", "and", "for", "the", "our", "how", "can", "you", "use", "run", "with", "what", "this", "that", "please", "project", "workspace" }) |noise| {
            if (std.ascii.eqlIgnoreCase(word, noise)) return;
        }
        if (self.contains(word)) return;
        self.items[self.len] = word;
        self.len += 1;
    }
};

fn keywords(query: String) Terms {
    var terms: Terms = .{};
    var i: usize = 0;
    while (i < query.len and terms.len < terms.items.len) {
        const start = i;
        while (i < query.len and std.ascii.isAlphanumeric(query[i])) i += 1;
        if (i != start) {
            const word = query[start..i];
            const singular = if (word.len > 4 and std.ascii.endsWithIgnoreCase(word, "s") and !std.ascii.endsWithIgnoreCase(word, "ss")) word[0 .. word.len - 1] else word;
            terms.insert(if (std.ascii.eqlIgnoreCase(singular, "preferred") or std.ascii.eqlIgnoreCase(singular, "preference")) "prefer" else singular);
            continue;
        }
        // Adjacent UTF-8 ideographs work even in queries without whitespace.
        if (query[i] >= 0xe3 and query[i] <= 0xe9 and i + 6 <= query.len and query[i + 3] >= 0xe3 and query[i + 3] <= 0xe9) {
            terms.insert(query[i..][0..6]);
        }
        i += 1;
    }
    return terms;
}

test "project memory: isolated, ranked, revocable and private by default" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const store = Store{ .a = a, .io = t.io, .home = root, .workspace = root };
    var other = store;
    other.workspace = try std.fs.path.join(a, &.{ root, "another" });

    try t.expectEqual(0, (try store.search("bun", 5)).len);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, "memories", .{}));
    try store.configure(.project, true, true);
    const generation = (try store.read(.project)).generation;
    const cli: Source = .{ .kind = .cli };
    try t.expectError(error.SensitiveMemory, store.add(.project, "API_KEY=1234", cli, null));
    try store.add(.project, "Run bun test for the parser", cli, null);
    try store.add(.project, "Run bun test for the parser", cli, null);
    try store.configure(.personal, true, false);
    try store.add(.personal, "Prefer bun and 中文回答", cli, null);
    const hits = try store.search("how do we run PARSER tests with Bun?", 1);
    try t.expectEqual(1, hits.len);
    try t.expectEqual(.project, hits[0].scope);
    try t.expectEqual(3, hits[0].score);
    try t.expectEqual(1, (try other.search("bun", 5)).len);
    try t.expectEqual(1, (try other.search("请用中文", 5)).len);
    try t.expectEqual(1, (try other.search("what is my preferred tool", 5)).len);
    try t.expectEqual(0, (try store.search("bundle", 5)).len);
    try t.expectEqual(0, (try store.search("par", 5)).len);
    try t.expectEqual(0, (try store.search("unrelated", 5)).len);
    try store.forget(.project, hits[0].entry.id);
    try store.add(.project, "bun test", .{ .kind = .user_convention }, generation);
    try t.expectEqual(0, (try store.read(.project)).entries.len);
    try store.configure(.personal, false, false);
    try t.expectEqual(0, (try store.search("bun", 5)).len);
    try t.expectEqual(1, (try store.read(.personal)).entries.len);
    try t.expectError(error.MemoryDisabled, store.add(.personal, "No", cli, null));
    try store.forget(.personal, "all");
    try t.expectEqual(0, (try store.read(.personal)).entries.len);
}
