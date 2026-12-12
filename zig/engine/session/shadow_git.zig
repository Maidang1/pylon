const std = @import("std");
const shell = @import("../../core/process.zig");
const fs = @import("../../core/fs.zig");

const Allocator = std.mem.Allocator;
pub const IdSet = std.AutoHashMapUnmanaged(u64, void);

/// Above this many non-ignored files or total bytes, the first snapshot is
/// refused and file snapshots stay off for the workspace (§8.4).
const MAX_FIRST_SNAPSHOT_FILES: usize = 20_000;
const MAX_FIRST_SNAPSHOT_BYTES: u64 = 1024 * 1024 * 1024;
const MAX_SNAPSHOT_FILE_BYTES: u64 = 50 * 1024 * 1024;
const GIT_TIMEOUT_MS = 120_000;

/// Last commit a session wrote, so an unchanged tree reuses it.
pub const LastCommit = struct {
    tree: ?[]u8 = null,
    commit: ?[]u8 = null,

    pub fn deinit(self: *LastCommit, a: Allocator) void {
        if (self.tree) |t| a.free(t);
        if (self.commit) |c| a.free(c);
        self.* = .{};
    }

    fn set(self: *LastCommit, a: Allocator, tree: []const u8, commit: []const u8) void {
        const t = a.dupe(u8, tree) catch return;
        const c = a.dupe(u8, commit) catch {
            a.free(t);
            return;
        };
        self.deinit(a);
        self.tree = t;
        self.commit = c;
    }
};

pub const Restored = struct {
    restored: std.ArrayList([]u8) = .empty,
    deleted: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Restored, a: Allocator) void {
        for (self.restored.items) |p| a.free(p);
        self.restored.deinit(a);
        for (self.deleted.items) |p| a.free(p);
        self.deleted.deinit(a);
    }
};

/// Git blob ids from observed writes. The all-zero id means the path was absent.
pub const BlobId = [40]u8;
pub const absent: BlobId = @splat('0');
pub fn blobId(bytes: []const u8) BlobId {
    var buf: [48]u8 = undefined;
    const header = std.fmt.bufPrint(&buf, "blob {d}\x00", .{bytes.len}) catch unreachable;
    var hash = std.crypto.hash.Sha1.init(.{});
    hash.update(header);
    hash.update(bytes);
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub const TurnWrites = struct {
    const Change = struct { before: BlobId, after: BlobId, continuous: bool = true };
    paths: std.StringHashMapUnmanaged(Change) = .empty,

    pub fn deinit(self: *TurnWrites, a: Allocator) void {
        var it = self.paths.keyIterator();
        while (it.next()) |p| a.free(p.*);
        self.paths.deinit(a);
        self.* = .{};
    }

    pub fn record(self: *TurnWrites, a: Allocator, path: []const u8, before: BlobId, after: BlobId) !void {
        if (self.paths.getPtr(path)) |change| {
            if (!std.mem.eql(u8, &change.after, &before)) change.continuous = false;
            change.after = after;
        } else {
            const owned = try a.dupe(u8, path);
            errdefer a.free(owned);
            try self.paths.put(a, owned, .{ .before = before, .after = after });
        }
    }
};

/// A bare repository per workspace under `<home>/shadow/`, used only through
/// plumbing commands with an isolated environment: it never touches the
/// user's own `.git`, HEAD, index or config (§8.1).
pub const ShadowGit = struct {
    allocator: Allocator,
    io: std.Io,
    home_dir: []const u8,
    workspace: []const u8,
    git_dir: []u8,
    max_first_files: usize = MAX_FIRST_SNAPSHOT_FILES,
    max_first_bytes: u64 = MAX_FIRST_SNAPSHOT_BYTES,
    max_file_bytes: u64 = MAX_SNAPSHOT_FILE_BYTES,

    mutex: std.Io.Mutex = .init,
    state: enum { unknown, ready, disabled } = .unknown,
    disabled_reason: []const u8 = "",
    notified: bool = false,

    pub fn init(allocator: Allocator, io: std.Io, home_dir: []const u8, workspace: []const u8) !ShadowGit {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(workspace, &digest, .{});
        const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
        return .{
            .allocator = allocator,
            .io = io,
            .home_dir = home_dir,
            .workspace = workspace,
            .git_dir = try std.fmt.allocPrint(allocator, "{s}/shadow/{s}.git", .{ home_dir, &hex }),
        };
    }

    pub fn deinit(self: *ShadowGit) void {
        self.allocator.free(self.git_dir);
        self.* = undefined;
    }

    /// Null when file snapshots are available, else why they are off.
    pub fn unavailableReason(self: *ShadowGit) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return if (self.state == .disabled) self.disabled_reason else null;
    }

    /// The reason snapshots are off, once per daemon (for a one-time notice).
    pub fn takeDisabledNotice(self: *ShadowGit) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.state != .disabled or self.notified) return null;
        self.notified = true;
        return self.disabled_reason;
    }

    /// Lazily probes git, creates the repository and checks the workspace size.
    /// Returns false (and stays off) when snapshots cannot be taken.
    fn ensureReady(self: *ShadowGit, session_id: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (self.state) {
            .ready => return true,
            .disabled => return false,
            .unknown => {},
        }
        self.prepareLocked(session_id) catch |err| {
            self.state = .disabled;
            self.disabled_reason = switch (err) {
                error.GitMissing => "git is not installed; install git to enable file undo",
                error.WorkspaceTooLarge => "the workspace has too many files for snapshots; add a .gitignore",
                else => "the shadow repository could not be created",
            };
            std.log.warn("file snapshots disabled: {s} ({s})", .{ self.disabled_reason, @errorName(err) });
            return false;
        };
        self.state = .ready;
        return true;
    }

    fn prepareLocked(self: *ShadowGit, session_id: []const u8) !void {
        const a = self.allocator;
        var probe = shell.run(a, self.io, .{ .token = null, .argv = &.{ "git", "--version" }, .cwd = self.workspace, .timeout_ms = 10_000 }) catch return error.GitMissing;
        defer probe.deinit(a);
        if (probe.exit_code != 0) return error.GitMissing;

        const head = try std.fmt.allocPrint(a, "{s}/HEAD", .{self.git_dir});
        defer a.free(head);
        if (!fs.fileExists(self.io, head)) {
            const parent = std.fs.path.dirname(self.git_dir).?;
            try std.Io.Dir.cwd().createDirPath(self.io, parent);
            fs.chmodPath(a, parent, 0o700);
            var created_repo = false;
            errdefer if (created_repo) std.Io.Dir.cwd().deleteTree(self.io, self.git_dir) catch {};

            var res = try shell.run(a, self.io, .{ .token = null, .argv = &.{ "git", "init", "--bare", "-q", self.git_dir }, .cwd = self.workspace, .timeout_ms = 30_000 });
            defer res.deinit(a);
            if (res.exit_code != 0) return error.GitInitFailed;
            created_repo = true;
            fs.chmodPath(a, self.git_dir, 0o700);
            const marker = try std.fmt.allocPrint(a, "{s}/pylon-workspace", .{self.git_dir});
            defer a.free(marker);
            const line = try std.fmt.allocPrint(a, "{s}\n", .{self.workspace});
            defer a.free(line);
            try fs.atomicWriteFile(a, self.io, marker, line, .fromMode(0o600));

            // First snapshot of this workspace: refuse huge trees up front and
            // exclude individual oversized files. On error, `created_repo`
            // removes the bare repo so restart does not bypass this check.
            var listing = try self.git(session_id, &.{ "ls-files", "--others", "--exclude-standard", "-z" }, 64 * 1024 * 1024);
            defer listing.deinit(a);
            if (listing.exit_code != 0) return error.GitFailed;
            if (listing.truncated) return error.WorkspaceTooLarge;

            var count: usize = 0;
            var total_bytes: u64 = 0;
            var large_files: std.ArrayList([]const u8) = .empty;
            defer large_files.deinit(a);

            const ws_trim = std.mem.trimEnd(u8, self.workspace, "/");
            var it = std.mem.splitScalar(u8, listing.stdout, 0);
            while (it.next()) |rel| {
                if (rel.len == 0) continue;
                count += 1;
                if (count > self.max_first_files) return error.WorkspaceTooLarge;
                const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ ws_trim, rel });
                defer a.free(full);
                const st = std.Io.Dir.cwd().statFile(self.io, full, .{}) catch continue;
                if (st.size > self.max_file_bytes) {
                    try large_files.append(a, rel);
                    continue;
                }
                total_bytes += st.size;
                if (total_bytes > self.max_first_bytes) return error.WorkspaceTooLarge;
            }
            if (large_files.items.len > 0) {
                try self.appendExcludes(large_files.items);
                std.log.warn("shadow git excluded {d} oversized file(s) (> {d} bytes)", .{ large_files.items.len, self.max_file_bytes });
            }
        }
    }

    /// Runs git with the isolated environment (passed through `env`, since
    /// the process runner only takes argv).
    fn git(self: *ShadowGit, session_id: []const u8, args: []const []const u8, max_output: usize) !shell.RunResult {
        return self.gitInput(session_id, args, max_output, null);
    }

    fn gitInput(self: *ShadowGit, session_id: []const u8, args: []const []const u8, max_output: usize, input: ?[]const u8) !shell.RunResult {
        const a = self.allocator;
        const git_dir_env = try std.fmt.allocPrint(a, "GIT_DIR={s}", .{self.git_dir});
        defer a.free(git_dir_env);
        const work_tree_env = try std.fmt.allocPrint(a, "GIT_WORK_TREE={s}", .{self.workspace});
        defer a.free(work_tree_env);
        const index_env = try std.fmt.allocPrint(a, "GIT_INDEX_FILE={s}/index-{s}", .{ self.git_dir, session_id });
        defer a.free(index_env);

        const fixed = [_][]const u8{
            "env",
            git_dir_env,
            work_tree_env,
            index_env,
            "GIT_CONFIG_NOSYSTEM=1",
            "GIT_CONFIG_GLOBAL=/dev/null",
            "GIT_TERMINAL_PROMPT=0",
            "GIT_AUTHOR_NAME=pylon",
            "GIT_AUTHOR_EMAIL=pylon@localhost",
            "GIT_COMMITTER_NAME=pylon",
            "GIT_COMMITTER_EMAIL=pylon@localhost",
            "git",
            if (std.mem.eql(u8, args[0], "add")) "--no-literal-pathspecs" else "--literal-pathspecs",
            "-c",
            "core.autocrlf=false",
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "core.quotepath=false",
        };
        const argv = try a.alloc([]const u8, fixed.len + args.len);
        defer a.free(argv);
        @memcpy(argv[0..fixed.len], &fixed);
        @memcpy(argv[fixed.len..], args);
        return shell.run(a, self.io, .{ .token = null, .argv = argv, .cwd = self.workspace, .timeout_ms = GIT_TIMEOUT_MS, .max_output = max_output, .stdin_data = input });
    }

    fn gitOut(self: *ShadowGit, session_id: []const u8, args: []const []const u8) ![]u8 {
        var res = try self.git(session_id, args, 1024 * 1024);
        defer res.deinit(self.allocator);
        if (res.exit_code != 0) {
            std.log.warn("shadow git {s} failed: {s}", .{ args[0], std.mem.trim(u8, res.stderr, " \r\n\t") });
            return error.GitFailed;
        }
        return self.allocator.dupe(u8, std.mem.trim(u8, res.stdout, " \r\n\t"));
    }

    /// Snapshots the workspace and points `refs/pylon/<session>/<entry_id>`
    /// at the commit. Returns the owned commit sha, or null when snapshots are off.
    /// Commits have no parent: each one is reachable only through its own ref,
    /// so `pruneRefs` actually frees the snapshots it drops.
    pub fn snapshot(self: *ShadowGit, session_id: []const u8, entry_id: u64, last: *LastCommit) !?[]u8 {
        const a = self.allocator;
        const tree = (try self.captureTree(session_id)) orelse return null;
        defer a.free(tree);
        const commit = if (last.tree != null and last.commit != null and std.mem.eql(u8, last.tree.?, tree))
            try a.dupe(u8, last.commit.?)
        else blk: {
            var msg_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "pylon {s} {d}", .{ session_id[0..@min(session_id.len, 64)], entry_id }) catch "pylon";
            break :blk try self.gitOut(session_id, &.{ "commit-tree", tree, "-m", msg });
        };
        errdefer a.free(commit);
        try self.setRef(session_id, entry_id, commit);
        last.set(a, tree, commit);
        return commit;
    }

    pub fn captureTree(self: *ShadowGit, session_id: []const u8) !?[]u8 {
        if (!self.ensureReady(session_id)) return null;
        const a = self.allocator;
        {
            var add = try self.stageWorkspace(session_id);
            defer add.deinit(a);
            if (add.exit_code != 0) {
                std.log.warn("shadow git add failed: {s}", .{std.mem.trim(u8, add.stderr, " \r\n\t")});
                return error.GitFailed;
            }
        }
        return try self.gitOut(session_id, &.{"write-tree"});
    }

    fn setRef(self: *ShadowGit, session_id: []const u8, entry_id: u64, commit: []const u8) !void {
        const a = self.allocator;
        var ref_buf: [160]u8 = undefined;
        const ref = try std.fmt.bufPrint(&ref_buf, "refs/pylon/{s}/{d}", .{ session_id, entry_id });
        const updated = try self.gitOut(session_id, &.{ "update-ref", ref, commit });
        a.free(updated);
    }

    /// Keep both endpoints under one retention ref. Its parent is the before
    /// commit and its tree contains the after state.
    pub fn saveTransition(self: *ShadowGit, session_id: []const u8, entry_id: u64, before: []const u8, after: []const u8) ![]u8 {
        const a = self.allocator;
        const tree = try std.fmt.allocPrint(a, "{s}^{{tree}}", .{after});
        defer a.free(tree);
        const pair = try self.gitOut(session_id, &.{ "commit-tree", tree, "-p", before, "-m", "pylon file transition" });
        errdefer a.free(pair);
        try self.setRef(session_id, entry_id, pair);
        return pair;
    }

    /// Stage only regular-file changes whose observed endpoints match both trees.
    /// Unobserved shell/subprocess writes and interrupted write chains stay on disk.
    pub fn saveTurnWrites(self: *ShadowGit, session_id: []const u8, id: u64, before: []const u8, writes: *const TurnWrites) !void {
        const a = self.allocator;
        const live = (try self.captureTree(session_id)) orelse return error.SnapshotsDisabled;
        defer a.free(live);
        const filtered = if (writes.paths.count() > 0)
            self.attributedUndoTree(session_id, before, live, writes) catch |err| {
                a.free(try self.saveTransition(session_id, id, before, live));
                return err;
            }
        else
            null;
        const tree = filtered orelse {
            a.free(try self.saveTransition(session_id, id, before, live));
            return;
        };
        defer a.free(tree);
        // Both modes start at the full end tree. Parent 1 restores the original
        // checkpoint. Parent 2 reverses just the observed writes, keeping other
        // turn-time edits on both sides of the three-way merge.
        const safe = try self.gitOut(session_id, &.{ "commit-tree", tree, "-m", "pylon attributed undo" });
        defer a.free(safe);
        const pair = try self.gitOut(session_id, &.{ "commit-tree", live, "-p", before, "-p", safe, "-m", "pylon turn endpoints" });
        defer a.free(pair);
        try self.setRef(session_id, id, pair);
    }

    fn attributedUndoTree(self: *ShadowGit, session_id: []const u8, before: []const u8, live: []const u8, writes: *const TurnWrites) !?[]u8 {
        const a = self.allocator;
        var diff = try self.git(session_id, &.{ "diff-tree", "-r", "-t", "--no-renames", "--no-abbrev", "--raw", "-z", before, live }, 64 * 1024 * 1024);
        defer diff.deinit(a);
        if (diff.exit_code != 0 or diff.truncated) return error.GitFailed;
        const index = try std.fmt.allocPrint(a, "{s}.merge", .{session_id});
        defer a.free(index);
        var entries: std.Io.Writer.Allocating = .init(a);
        defer entries.deinit();
        var records = std.mem.tokenizeScalar(u8, diff.stdout, 0);
        // A file/directory replacement spans paths without write evidence.
        // Leave that structural change to the whole-turn option.
        var removed: std.StringHashMapUnmanaged(void) = .empty;
        defer removed.deinit(a);
        while (records.next()) |header| {
            const path = records.next() orelse return error.GitFailed;
            if (std.mem.endsWith(u8, header, " D")) try removed.put(a, path, {});
        }
        records.reset();
        while (records.next()) |header| {
            const path = records.next() orelse return error.GitFailed;
            const change = writes.paths.get(path) orelse continue;
            var fields = std.mem.tokenizeScalar(u8, header, ' ');
            const old_mode = fields.next() orelse return error.GitFailed;
            const mode = fields.next() orelse return error.GitFailed;
            const old = fields.next() orelse return error.GitFailed;
            const new = fields.next() orelse return error.GitFailed;
            if (!change.continuous or !std.mem.eql(u8, old, &change.before) or !std.mem.eql(u8, new, &change.after)) continue;
            if (!std.mem.eql(u8, mode, "100644") and !std.mem.eql(u8, mode, "100755")) continue;
            if (!std.mem.eql(u8, old_mode, ":000000") and !std.mem.eql(u8, old_mode[1..], mode)) continue;
            var ancestor: ?[]const u8 = path;
            const collision = while (ancestor) |name| : (ancestor = std.fs.path.dirname(name)) {
                if (removed.contains(name)) break true;
            } else false;
            if (collision) continue;
            try entries.writer.print("{s} {s}\t{s}\x00", .{ old_mode[1..], old, path });
        }
        if (entries.written().len == 0) return null;
        a.free(try self.gitOut(index, &.{ "read-tree", "--reset", "-i", live }));
        var updated = try self.gitInput(index, &.{ "update-index", "-z", "--index-info" }, 1024 * 1024, entries.written());
        defer updated.deinit(a);
        if (updated.exit_code != 0) return error.GitFailed;
        return try self.gitOut(index, &.{"write-tree"});
    }

    /// Apply before -> after to an independent tree in the shadow index.
    /// A conflicting user edit stops the operation before touching live files.
    pub fn mergeTransition(self: *ShadowGit, session_id: []const u8, before: []const u8, current: []const u8, after: []const u8) ![]u8 {
        const a = self.allocator;
        const index = try std.fmt.allocPrint(a, "{s}.merge", .{session_id});
        defer a.free(index);
        a.free(try self.gitOut(index, &.{ "read-tree", "--reset", "-i", current }));
        a.free(try self.gitOut(index, &.{ "read-tree", "-i", "-m", "--aggressive", before, current, after }));
        const conflicts = try self.gitOut(index, &.{ "ls-files", "--unmerged" });
        defer a.free(conflicts);
        if (conflicts.len != 0) {
            // read-tree leaves file/directory changes unmerged even when the
            // live tree exactly matches the source. No merge is needed then.
            var same = try self.git(index, &.{ "diff", "--quiet", before, current, "--" }, 1024);
            defer same.deinit(a);
            if (same.exit_code == 1) return error.WorkspaceEditConflict;
            if (same.exit_code != 0) return error.GitFailed;
            const tree = try std.fmt.allocPrint(a, "{s}^{{tree}}", .{after});
            defer a.free(tree);
            return self.gitOut(index, &.{ "rev-parse", tree });
        }
        return self.gitOut(index, &.{"write-tree"});
    }

    /// Parentless checkpoints have no end snapshot. Historical one-parent
    /// transitions have no write evidence and require whole-turn opt-in.
    pub fn reverseTurn(self: *ShadowGit, session_id: []const u8, id: u64, current: []const u8, include_unattributed: bool) !?[]u8 {
        var buf: [160]u8 = undefined;
        const ref = try std.fmt.bufPrint(&buf, "refs/pylon/{s}/{d}", .{ session_id, id });
        var endpoint = try self.git(session_id, &.{ "rev-list", "-1", "--parents", ref }, 1024);
        defer endpoint.deinit(self.allocator);
        if (endpoint.exit_code != 0) return null;
        var words = std.mem.tokenizeAny(u8, endpoint.stdout, " \r\n");
        const end = words.next() orelse return null;
        const start = words.next() orelse return null;
        const attributed = words.next();
        const target = if (include_unattributed) start else attributed orelse return try self.allocator.dupe(u8, current);
        return try self.mergeTransition(session_id, end, current, target);
    }

    /// The merge only sees the shadow trees. Check paths omitted by Git
    /// before committing a rewind and before touching any live files.
    pub fn checkRestore(self: *ShadowGit, session_id: []const u8, target: []const u8, current: []const u8) !void {
        var diff = try self.git(session_id, &.{ "diff", "--name-status", "--no-renames", "-z", current, target }, 64 * 1024 * 1024);
        defer diff.deinit(self.allocator);
        if (diff.exit_code != 0 or diff.truncated) return error.GitFailed;
        try self.checkRestorePaths(session_id, diff.stdout);
    }

    fn checkRestorePaths(self: *ShadowGit, session_id: []const u8, changes: []const u8) !void {
        var it = std.mem.tokenizeScalar(u8, changes, 0);
        while (it.next()) |status| {
            const path = it.next() orelse return error.GitFailed;
            if (status[0] == 'A') {
                var parent = std.fs.path.dirname(path);
                while (parent) |dir| : (parent = std.fs.path.dirname(dir)) {
                    const ancestor = (try self.pathStat(dir)) orelse continue;
                    if (ancestor.kind == .directory) break;
                    // Only an indexed file being deleted may give way to a directory.
                    var tracked = try self.git(session_id, &.{ "ls-files", "--error-unmatch", "--", dir }, 1024);
                    defer tracked.deinit(self.allocator);
                    if (tracked.exit_code != 0) return error.WorkspaceEditConflict;
                    break;
                }
            }
            const st = (try self.pathStat(path)) orelse continue;
            if (st.kind == .file and st.size > self.max_file_bytes) return error.WorkspaceEditConflict;
            if (status[0] != 'A') continue;
            if (st.kind != .directory) return error.WorkspaceEditConflict;
            // A directory replaced by a file may contain tracked deletions.
            // Also include ignored files in the untracked check.
            var others = try self.git(session_id, &.{ "ls-files", "--others", "-z", "--", path }, 1024);
            defer others.deinit(self.allocator);
            if (others.exit_code != 0) return error.GitFailed;
            if (others.stdout.len != 0) return error.WorkspaceEditConflict;
        }
    }

    /// Makes the workspace match `target` for every path that differs between
    /// `current` and `target`; other paths are left alone (§8.3).
    pub fn restore(self: *ShadowGit, session_id: []const u8, target: []const u8, current: []const u8) !Restored {
        if (!self.ensureReady(session_id)) return error.SnapshotsDisabled;
        const a = self.allocator;
        var out: Restored = .{};
        errdefer out.deinit(a);

        var diff = try self.git(session_id, &.{ "diff", "--name-status", "--no-renames", "-z", current, target }, 64 * 1024 * 1024);
        defer diff.deinit(a);
        if (diff.exit_code != 0 or diff.truncated) return error.GitFailed;

        try self.checkRestorePaths(session_id, diff.stdout);
        var checkout: std.ArrayList([]const u8) = .empty;
        defer checkout.deinit(a);
        var it = std.mem.splitScalar(u8, diff.stdout, 0);
        while (it.next()) |status| {
            if (status.len == 0) continue;
            const path = it.next() orelse break;
            if (path.len == 0) continue;
            if (status[0] == 'D') {
                // Absent in the target: remove it and any directories it leaves empty.
                try self.removePath(path);
                try out.deleted.append(a, try a.dupe(u8, path));
            } else {
                try checkout.append(a, path);
                try out.restored.append(a, try a.dupe(u8, path));
            }
        }

        // Batches keep argv well below the OS limit.
        var start: usize = 0;
        while (start < checkout.items.len) {
            const end = @min(start + 200, checkout.items.len);
            const args = try a.alloc([]const u8, 3 + (end - start));
            defer a.free(args);
            args[0] = "checkout";
            args[1] = target;
            args[2] = "--";
            @memcpy(args[3..], checkout.items[start..end]);
            var res = try self.git(session_id, args, 1024 * 1024);
            defer res.deinit(a);
            if (res.exit_code != 0) {
                std.log.warn("shadow git checkout failed: {s}", .{std.mem.trim(u8, res.stderr, " \r\n\t")});
                return error.GitFailed;
            }
            start = end;
        }
        return out;
    }

    fn removePath(self: *ShadowGit, rel: []const u8) !void {
        const a = self.allocator;
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, self.workspace, "/"), rel });
        defer a.free(full);
        std.Io.Dir.cwd().deleteFile(self.io, full) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        var dir = std.fs.path.dirname(rel);
        while (dir) |d| : (dir = std.fs.path.dirname(d)) {
            const full_dir = std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, self.workspace, "/"), d }) catch return;
            defer a.free(full_dir);
            std.Io.Dir.cwd().deleteDir(self.io, full_dir) catch return; // stops at the first non-empty directory
        }
    }

    /// Entry ids that still have a file snapshot ref in this session. Empty
    /// when snapshots are off or the repository does not exist yet.
    pub fn refIds(self: *ShadowGit, session_id: []const u8, completed_only: bool) !IdSet {
        const a = self.allocator;
        var ids: IdSet = .empty;
        errdefer ids.deinit(a);
        if (self.unavailableReason() != null) return ids;
        const head = try std.fmt.allocPrint(a, "{s}/HEAD", .{self.git_dir});
        defer a.free(head);
        if (!fs.fileExists(self.io, head)) return ids;

        const prefix = try std.fmt.allocPrint(a, "refs/pylon/{s}/", .{session_id});
        defer a.free(prefix);
        var res = try self.git(session_id, &.{ "for-each-ref", "--format=%(refname) %(parent)", prefix }, 16 * 1024 * 1024);
        defer res.deinit(a);
        if (res.exit_code != 0) return error.GitFailed;
        var it = std.mem.tokenizeScalar(u8, res.stdout, '\n');
        while (it.next()) |ref| {
            if (!std.mem.startsWith(u8, ref, prefix)) continue;
            const space = std.mem.indexOfScalar(u8, ref, ' ') orelse continue;
            if (completed_only and ref[space + 1 ..].len == 0) continue;
            const id = std.fmt.parseInt(u64, ref[prefix.len..space], 10) catch continue;
            try ids.put(a, id, {});
        }
        return ids;
    }

    /// Deletes this session's refs whose entry is not in `keep` (§7.5), then
    /// lets git collect what became unreachable (§8.4). `gc --auto` only
    /// repacks once enough loose objects piled up and runs detached; git's
    /// own `gc.pid` lock keeps two sessions from collecting at once, and the
    /// one-hour grace protects objects another session wrote but has not
    /// referenced yet.
    pub fn pruneRefs(self: *ShadowGit, session_id: []const u8, keep: *const IdSet) void {
        const a = self.allocator;
        var ids = self.refIds(session_id, false) catch return;
        defer ids.deinit(a);
        var dropped: usize = 0;
        var it = ids.keyIterator();
        while (it.next()) |id| {
            if (keep.contains(id.*)) continue;
            var ref_buf: [160]u8 = undefined;
            const ref = std.fmt.bufPrint(&ref_buf, "refs/pylon/{s}/{d}", .{ session_id, id.* }) catch continue;
            var res = self.git(session_id, &.{ "update-ref", "-d", ref }, 64 * 1024) catch continue;
            defer res.deinit(a);
            if (res.exit_code == 0) dropped += 1;
        }
        if (dropped == 0) return;
        var gc = self.git(session_id, &.{ "gc", "--auto", "--quiet", "--prune=1.hour.ago" }, 64 * 1024) catch return;
        defer gc.deinit(a);
        if (gc.exit_code != 0) std.log.warn("shadow git gc failed: {s}", .{std.mem.trim(u8, gc.stderr, " \r\n\t")});
    }

    fn stageWorkspace(self: *ShadowGit, session_id: []const u8) !shell.RunResult {
        const a = self.allocator;
        var listing = try self.git(session_id, &.{ "ls-files", "--others", "--modified", "--exclude-standard", "-z" }, 64 * 1024 * 1024);
        defer listing.deinit(a);
        if (listing.exit_code != 0 or listing.truncated) return error.GitFailed;

        // Ignore rules do not apply to tracked files. Exclude oversized paths
        // from this add only, retaining their old index entry, not a deletion.
        var specs: std.Io.Writer.Allocating = .init(a);
        defer specs.deinit();
        var it = std.mem.tokenizeScalar(u8, listing.stdout, 0);
        while (it.next()) |rel| {
            const st = (try self.pathStat(rel)) orelse continue;
            if (st.kind == .file and st.size > self.max_file_bytes)
                try specs.writer.print(":(exclude,literal){s}\x00", .{rel});
        }
        if (specs.written().len == 0) return self.git(session_id, &.{ "add", "-A" }, 1024 * 1024);
        return self.gitInput(session_id, &.{ "add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul" }, 1024 * 1024, specs.written());
    }

    fn pathStat(self: *ShadowGit, rel: []const u8) !?std.Io.Dir.Stat {
        const full = try std.fs.path.join(self.allocator, &.{ self.workspace, rel });
        defer self.allocator.free(full);
        return std.Io.Dir.cwd().statFile(self.io, full, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        };
    }

    fn appendExcludes(self: *ShadowGit, rels: []const []const u8) !void {
        const a = self.allocator;
        const exclude_path = try std.fmt.allocPrint(a, "{s}/info/exclude", .{self.git_dir});
        defer a.free(exclude_path);
        if (std.fs.path.dirname(exclude_path)) |dir| try std.Io.Dir.cwd().createDirPath(self.io, dir);
        var file = try std.Io.Dir.cwd().createFile(self.io, exclude_path, .{ .truncate = false, .permissions = .fromMode(0o600) });
        defer file.close(self.io);
        const end_pos = try file.length(self.io);
        var write_buf: [4096]u8 = undefined;
        var fw = file.writer(self.io, &write_buf);
        try fw.seekTo(end_pos);
        for (rels) |rel| {
            try fw.interface.writeByte('/');
            try fw.interface.writeAll(rel);
            try fw.interface.writeByte('\n');
        }
        try fw.interface.flush();
    }
};

test "ShadowGit snapshot and restore reverts modified and newly created files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_sg_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const home = try std.fmt.allocPrint(a, "{s}/home", .{root});
    defer a.free(home);
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{root});
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, home);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    const f1 = try std.fmt.allocPrint(a, "{s}/a.txt", .{ws});
    defer a.free(f1);
    const f_keep = try std.fmt.allocPrint(a, "{s}/keep.txt", .{ws});
    defer a.free(f_keep);
    const f_new = try std.fmt.allocPrint(a, "{s}/sub/new.txt", .{ws});
    defer a.free(f_new);
    try fs.atomicWriteFile(a, io, f1, "v1\n", .fromMode(0o644));
    try fs.atomicWriteFile(a, io, f_keep, "untouched\n", .fromMode(0o644));

    var sg = try ShadowGit.init(a, io, home, ws);
    defer sg.deinit();
    var last: LastCommit = .{};
    defer last.deinit(a);

    const c1 = (try sg.snapshot("s1", 1, &last)).?;
    defer a.free(c1);

    try fs.atomicWriteFile(a, io, f1, "v2\n", .fromMode(0o644));
    try fs.atomicWriteFile(a, io, f_new, "created\n", .fromMode(0o644));
    const c2 = (try sg.snapshot("s1", 2, &last)).?;
    defer a.free(c2);

    var restored = try sg.restore("s1", c1, c2);
    defer restored.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), restored.restored.items.len);
    try std.testing.expectEqual(@as(usize, 1), restored.deleted.items.len);

    const after_f1 = try std.Io.Dir.cwd().readFileAlloc(io, f1, a, .limited(4096));
    defer a.free(after_f1);
    try std.testing.expectEqualStrings("v1\n", after_f1);
    try std.testing.expect(!fs.fileExists(io, f_new));
    try std.testing.expect(fs.fileExists(io, f_keep));
}

test "ShadowGit refuses oversized workspace persistently across restarts and excludes huge files" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_sglim_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const home = try std.fmt.allocPrint(a, "{s}/home", .{root});
    defer a.free(home);
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{root});
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, home);
    try std.Io.Dir.cwd().createDirPath(io, ws);

    for (0..3) |idx| {
        const p = try std.fmt.allocPrint(a, "{s}/f{d}.txt", .{ ws, idx });
        defer a.free(p);
        try fs.atomicWriteFile(a, io, p, "x", .fromMode(0o644));
    }

    // Too many files -> disabled AND bare repo removed so restart also refuses.
    {
        var sg1 = try ShadowGit.init(a, io, home, ws);
        defer sg1.deinit();
        sg1.max_first_files = 2;
        var last1: LastCommit = .{};
        defer last1.deinit(a);
        try std.testing.expect((try sg1.snapshot("s1", 1, &last1)) == null);
        try std.testing.expect(sg1.unavailableReason() != null);
    }
    {
        var sg2 = try ShadowGit.init(a, io, home, ws);
        defer sg2.deinit();
        sg2.max_first_files = 2;
        var last2: LastCommit = .{};
        defer last2.deinit(a);
        try std.testing.expect((try sg2.snapshot("s1", 1, &last2)) == null);
        try std.testing.expect(sg2.unavailableReason() != null);
    }

    // Oversized single file is written to info/exclude and left out of the snapshot.
    const big_path = try std.fmt.allocPrint(a, "{s}/big.bin", .{ws});
    defer a.free(big_path);
    const big_buf = try a.alloc(u8, 128);
    defer a.free(big_buf);
    @memset(big_buf, 'Z');
    try fs.atomicWriteFile(a, io, big_path, big_buf, .fromMode(0o644));

    var sg3 = try ShadowGit.init(a, io, home, ws);
    defer sg3.deinit();
    sg3.max_file_bytes = 64;
    var last3: LastCommit = .{};
    defer last3.deinit(a);
    const c = (try sg3.snapshot("s1", 1, &last3)).?;
    defer a.free(c);

    const exclude_path = try std.fmt.allocPrint(a, "{s}/info/exclude", .{sg3.git_dir});
    defer a.free(exclude_path);
    const ex = try std.Io.Dir.cwd().readFileAlloc(io, exclude_path, a, .limited(4096));
    defer a.free(ex);
    try std.testing.expect(std.mem.indexOf(u8, ex, "/big.bin\n") != null);

    const tracked = try std.fs.path.join(a, &.{ ws, "f0.txt" });
    defer a.free(tracked);
    try fs.atomicWriteFile(a, io, tracked, big_buf, .fromMode(0o644));
    const other = try std.fs.path.join(a, &.{ ws, "f1.txt" });
    defer a.free(other);
    try fs.atomicWriteFile(a, io, other, "updated", .fromMode(0o644));
    const tree = (try sg3.captureTree("s1")).?;
    defer a.free(tree);
    const changed = try sg3.gitOut("s1", &.{ "diff", "--name-only", c, tree });
    defer a.free(changed);
    try std.testing.expectEqualStrings("f1.txt", changed);
    try fs.atomicWriteFile(a, io, tracked, "small again", .fromMode(0o644));
    const shrunk = (try sg3.captureTree("s1")).?;
    defer a.free(shrunk);
    const paths = try sg3.gitOut("s1", &.{ "diff", "--name-only", tree, shrunk });
    defer a.free(paths);
    try std.testing.expectEqualStrings("f0.txt", paths);
    try fs.atomicWriteFile(a, io, tracked, big_buf, .fromMode(0o644));
    try std.testing.expectError(error.WorkspaceEditConflict, sg3.restore("s1", c, shrunk));
}

test "ShadowGit pruneRefs drops unkept refs and leaves their commits unreachable" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&tmp_buf, "/tmp/pylon_sgprune_{d}", .{std.Io.Clock.real.now(io).toNanoseconds()});
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const home = try std.fmt.allocPrint(a, "{s}/home", .{root});
    defer a.free(home);
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{root});
    defer a.free(ws);
    try std.Io.Dir.cwd().createDirPath(io, home);
    try std.Io.Dir.cwd().createDirPath(io, ws);
    const f = try std.fmt.allocPrint(a, "{s}/a.txt", .{ws});
    defer a.free(f);

    var sg = try ShadowGit.init(a, io, home, ws);
    defer sg.deinit();
    var last: LastCommit = .{};
    defer last.deinit(a);

    var commits: [3][]u8 = undefined;
    for (&commits, 0..) |*c, i| {
        const body = try std.fmt.allocPrint(a, "v{d}\n", .{i});
        defer a.free(body);
        try fs.atomicWriteFile(a, io, f, body, .fromMode(0o644));
        c.* = (try sg.snapshot("s1", i + 1, &last)).?;
    }
    defer for (commits) |c| a.free(c);
    // Another session's refs are never touched.
    const other = (try sg.snapshot("s2", 1, &last)).?;
    defer a.free(other);

    var keep: IdSet = .empty;
    defer keep.deinit(a);
    try keep.put(a, 3, {});
    sg.pruneRefs("s1", &keep);

    var left = try sg.refIds("s1", false);
    defer left.deinit(a);
    try std.testing.expectEqual(@as(u32, 1), left.count());
    try std.testing.expect(left.contains(3));
    var other_left = try sg.refIds("s2", false);
    defer other_left.deinit(a);
    try std.testing.expect(other_left.contains(1));

    var reachable = try sg.git("s1", &.{ "rev-list", "--all" }, 1024 * 1024);
    defer reachable.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, reachable.stdout, commits[0]) == null);
    try std.testing.expect(std.mem.indexOf(u8, reachable.stdout, commits[1]) == null);
    try std.testing.expect(std.mem.indexOf(u8, reachable.stdout, commits[2]) != null);
}

test "legacy turn transitions keep live files by default and can still be fully reversed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDir(io, "workspace", .default_dir);
    const ws = try tmp.dir.realPathFileAlloc(io, "workspace", a);
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    var sg = try ShadowGit.init(a, io, home, ws);
    var last: LastCommit = .{};
    const before = (try sg.snapshot("legacy", 1, &last)).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/draft", .data = "unattributed" });
    const after = (try sg.captureTree("legacy")).?;
    _ = try sg.saveTransition("legacy", 1, before, after);
    const safe = (try sg.reverseTurn("legacy", 1, after, false)).?;
    try std.testing.expectEqualStrings(after, safe);
    const full = (try sg.reverseTurn("legacy", 1, after, true)).?;
    try std.testing.expectEqualStrings(last.tree.?, full);
}

test "attributing an added file cannot replace a checkpoint directory or its descendants" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "workspace/notes");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/notes/draft", .data = "user" });
    const ws = try tmp.dir.realPathFileAlloc(io, "workspace", a);
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    var sg = try ShadowGit.init(a, io, home, ws);
    var last: LastCommit = .{};
    const before = (try sg.snapshot("types", 1, &last)).?;
    try tmp.dir.deleteTree(io, "workspace/notes");
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/notes", .data = "agent" });
    try tmp.dir.writeFile(io, .{ .sub_path = "workspace/independent", .data = "agent" });
    var writes: TurnWrites = .{};
    try writes.record(a, "notes", absent, blobId("agent"));
    try writes.record(a, "independent", absent, blobId("agent"));
    try sg.saveTurnWrites("types", 1, before, &writes);
    const after = (try sg.captureTree("types")).?;
    const safe = (try sg.reverseTurn("types", 1, after, false)).?;
    const delta = try sg.gitOut("types", &.{ "diff", "--name-only", after, safe });
    try std.testing.expectEqualStrings("independent", delta);
    const full = (try sg.reverseTurn("types", 1, after, true)).?;
    try std.testing.expectEqualStrings(last.tree.?, full);
}
