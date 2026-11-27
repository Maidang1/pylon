const std = @import("std");
const shell = @import("../ptc/shell.zig");
const store_mod = @import("store.zig");

const Allocator = std.mem.Allocator;

/// Above this many non-ignored files the first snapshot is refused and file
/// snapshots stay off for the workspace (docs/persistence-design.md §8.4).
const MAX_FIRST_SNAPSHOT_FILES = 20_000;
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

/// A bare repository per workspace under `<home>/shadow/`, used only through
/// plumbing commands with an isolated environment: it never touches the
/// user's own `.git`, HEAD, index or config (§8.1).
pub const ShadowGit = struct {
    allocator: Allocator,
    io: std.Io,
    home_dir: []const u8,
    workspace: []const u8,
    git_dir: []u8,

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
        var probe = shell.run(a, self.io, .{ .argv = &.{ "git", "--version" }, .cwd = self.workspace, .timeout_ms = 10_000 }) catch return error.GitMissing;
        defer probe.deinit(a);
        if (probe.exit_code != 0) return error.GitMissing;

        const head = try std.fmt.allocPrint(a, "{s}/HEAD", .{self.git_dir});
        defer a.free(head);
        if (!store_mod.fileExists(self.io, head)) {
            const parent = std.fs.path.dirname(self.git_dir).?;
            try std.Io.Dir.cwd().createDirPath(self.io, parent);
            store_mod.chmodPath(a, parent, 0o700);
            var res = try shell.run(a, self.io, .{ .argv = &.{ "git", "init", "--bare", "-q", self.git_dir }, .cwd = self.workspace, .timeout_ms = 30_000 });
            defer res.deinit(a);
            if (res.exit_code != 0) return error.GitInitFailed;
            store_mod.chmodPath(a, self.git_dir, 0o700);
            const marker = try std.fmt.allocPrint(a, "{s}/pylon-workspace", .{self.git_dir});
            defer a.free(marker);
            const line = try std.fmt.allocPrint(a, "{s}\n", .{self.workspace});
            defer a.free(line);
            try store_mod.atomicWriteFile(a, self.io, marker, line, .fromMode(0o600));

            // First snapshot of this workspace: refuse huge trees up front.
            var listing = try self.git(session_id, &.{ "ls-files", "--others", "--exclude-standard", "-z" }, 64 * 1024 * 1024);
            defer listing.deinit(a);
            if (std.mem.count(u8, listing.stdout, "\x00") > MAX_FIRST_SNAPSHOT_FILES) return error.WorkspaceTooLarge;
        }
    }

    /// Runs git with the isolated environment (passed through `env`, since
    /// the process runner only takes argv).
    fn git(self: *ShadowGit, session_id: []const u8, args: []const []const u8, max_output: usize) !shell.RunResult {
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
        return shell.run(a, self.io, .{ .argv = argv, .cwd = self.workspace, .timeout_ms = GIT_TIMEOUT_MS, .max_output = max_output });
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
    pub fn snapshot(self: *ShadowGit, session_id: []const u8, entry_id: u64, last: *LastCommit) !?[]u8 {
        if (!self.ensureReady(session_id)) return null;
        const a = self.allocator;
        {
            var add = try self.git(session_id, &.{ "add", "-A" }, 1024 * 1024);
            defer add.deinit(a);
            if (add.exit_code != 0) {
                std.log.warn("shadow git add failed: {s}", .{std.mem.trim(u8, add.stderr, " \r\n\t")});
                return error.GitFailed;
            }
        }
        const tree = try self.gitOut(session_id, &.{"write-tree"});
        defer a.free(tree);

        const commit = if (last.tree != null and last.commit != null and std.mem.eql(u8, last.tree.?, tree))
            try a.dupe(u8, last.commit.?)
        else blk: {
            var msg_buf: [96]u8 = undefined;
            const msg = std.fmt.bufPrint(&msg_buf, "pylon {s} {d}", .{ session_id[0..@min(session_id.len, 64)], entry_id }) catch "pylon";
            break :blk if (last.commit) |parent|
                try self.gitOut(session_id, &.{ "commit-tree", tree, "-p", parent, "-m", msg })
            else
                try self.gitOut(session_id, &.{ "commit-tree", tree, "-m", msg });
        };
        errdefer a.free(commit);
        last.set(a, tree, commit);

        var ref_buf: [160]u8 = undefined;
        const ref = try std.fmt.bufPrint(&ref_buf, "refs/pylon/{s}/{d}", .{ session_id, entry_id });
        const updated = try self.gitOut(session_id, &.{ "update-ref", ref, commit });
        a.free(updated);
        return commit;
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
        if (diff.exit_code != 0) return error.GitFailed;

        var checkout: std.ArrayList([]const u8) = .empty;
        defer checkout.deinit(a);
        var it = std.mem.splitScalar(u8, diff.stdout, 0);
        while (it.next()) |status| {
            if (status.len == 0) continue;
            const path = it.next() orelse break;
            if (path.len == 0) continue;
            if (status[0] == 'D') {
                // Absent in the target: remove it and any directories it leaves empty.
                self.removePath(path);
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

    fn removePath(self: *ShadowGit, rel: []const u8) void {
        const a = self.allocator;
        if (std.mem.indexOf(u8, rel, "..") != null) return;
        const full = std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, self.workspace, "/"), rel }) catch return;
        defer a.free(full);
        std.Io.Dir.cwd().deleteFile(self.io, full) catch return;
        var dir = std.fs.path.dirname(rel);
        while (dir) |d| : (dir = std.fs.path.dirname(d)) {
            const full_dir = std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, self.workspace, "/"), d }) catch return;
            defer a.free(full_dir);
            std.Io.Dir.cwd().deleteDir(self.io, full_dir) catch return; // stops at the first non-empty directory
        }
    }

    /// Drops the refs of entries that are no longer kept (§7.5).
    pub fn deleteRef(self: *ShadowGit, session_id: []const u8, entry_id: u64) void {
        if (self.unavailableReason() != null) return;
        var ref_buf: [160]u8 = undefined;
        const ref = std.fmt.bufPrint(&ref_buf, "refs/pylon/{s}/{d}", .{ session_id, entry_id }) catch return;
        var res = self.git(session_id, &.{ "update-ref", "-d", ref }, 64 * 1024) catch return;
        res.deinit(self.allocator);
    }
};
