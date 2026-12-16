//! Read user, project and plugin configuration and apply persisted trust decisions.
const std = @import("std");
const Allocator = std.mem.Allocator;
const frames = @import("../../core/protocol/frames.zig");
const plugins = @import("../extensibility/plugins/store.zig");
const server = @import("server_entry.zig");
const ServerEntry = server.ServerEntry;
const ServerSource = server.ServerSource;
const KeyVal = server.KeyVal;

pub const EnvLookupFn = *const fn (ctx: ?*const anyopaque, name: []const u8) ?[]const u8;

pub const EnvLookup = struct {
    ctx: ?*const anyopaque = null,
    get_fn: EnvLookupFn,

    pub fn get(self: EnvLookup, name: []const u8) ?[]const u8 {
        return self.get_fn(self.ctx, name);
    }
};

pub fn isValidServerName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    for (name) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '_' or c == '-')) return false;
    }
    return true;
}

/// Expands `${VAR}` and `${VAR:-default}` using `lookup`.
/// Returns `error.MissingEnvVar` if a variable without a default is undefined.
pub fn expandEnvVars(a: Allocator, input: []const u8, lookup: EnvLookup, missing_out: *?[]u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    var i: usize = 0;
    while (i < input.len) {
        if (i + 1 < input.len and input[i] == '$' and input[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, input, i + 2, '}')) |close| {
                const expr = input[i + 2 .. close];
                if (std.mem.indexOf(u8, expr, ":-")) |sep| {
                    const var_name = expr[0..sep];
                    const default_val = expr[sep + 2 ..];
                    const val = lookup.get(var_name) orelse default_val;
                    try aw.writer.writeAll(val);
                } else {
                    const val = lookup.get(expr) orelse {
                        if (missing_out.* == null) missing_out.* = try a.dupe(u8, expr);
                        return error.MissingEnvVar;
                    };
                    try aw.writer.writeAll(val);
                }
                i = close + 1;
                continue;
            }
        }
        try aw.writer.writeByte(input[i]);
        i += 1;
    }
    return aw.toOwnedSlice();
}

const TrustEntry = struct {
    command: ?[]u8 = null,
    args: std.ArrayList([]u8) = .empty,
    env: std.ArrayList(KeyVal) = .empty,
    cwd: ?[]u8 = null,
    url: ?[]u8 = null,
    headers: std.ArrayList(KeyVal) = .empty,

    fn deinit(self: *TrustEntry, a: Allocator) void {
        if (self.command) |c| a.free(c);
        for (self.args.items) |s| a.free(s);
        self.args.deinit(a);
        for (self.env.items) |*kv| kv.deinit(a);
        self.env.deinit(a);
        if (self.cwd) |dir| a.free(dir);
        if (self.url) |u| a.free(u);
        for (self.headers.items) |*kv| kv.deinit(a);
        self.headers.deinit(a);
        self.* = undefined;
    }
};

fn sortKeyVals(items: []KeyVal) void {
    std.mem.sort(KeyVal, items, {}, struct {
        fn less(_: void, x: KeyVal, y: KeyVal) bool {
            return std.mem.lessThan(u8, x.key, y.key);
        }
    }.less);
}

fn loadTrustKeyVals(a: Allocator, obj: std.json.ObjectMap, field: []const u8, out: *std.ArrayList(KeyVal)) void {
    const map = frames.getObjectField(obj, field) orelse return;
    var it = map.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .string) continue;
        const k = a.dupe(u8, kv.key_ptr.*) catch continue;
        const v = a.dupe(u8, kv.value_ptr.string) catch {
            a.free(k);
            continue;
        };
        out.append(a, .{ .key = k, .value = v }) catch {
            a.free(k);
            a.free(v);
        };
    }
    sortKeyVals(out.items);
}

fn freeTrustMap(a: Allocator, map: *std.StringHashMapUnmanaged(TrustEntry)) void {
    var it = map.iterator();
    while (it.next()) |kv| {
        a.free(kv.key_ptr.*);
        kv.value_ptr.deinit(a);
    }
    map.deinit(a);
}

fn loadTrustMap(a: Allocator, io: std.Io, config_path: []const u8) std.StringHashMapUnmanaged(TrustEntry) {
    var map: std.StringHashMapUnmanaged(TrustEntry) = .empty;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, config_path, a, .limited(1024 * 1024)) catch return map;
    defer a.free(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch return map;
    defer parsed.deinit();
    if (parsed.value != .object) return map;
    const trust_obj = frames.getObjectField(parsed.value.object, "mcp_trust") orelse return map;

    var it = trust_obj.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const obj = kv.value_ptr.object;
        var te: TrustEntry = .{};
        errdefer te.deinit(a);
        if (frames.getStringField(obj, "command")) |cmd| {
            te.command = a.dupe(u8, cmd) catch continue;
        }
        if (frames.getStringField(obj, "cwd")) |dir| {
            te.cwd = a.dupe(u8, dir) catch {
                te.deinit(a);
                continue;
            };
        }
        if (obj.get("args")) |av| {
            if (av == .array) {
                for (av.array.items) |item| {
                    if (item == .string) te.args.append(a, a.dupe(u8, item.string) catch continue) catch continue;
                }
            }
        }
        if (frames.getStringField(obj, "url")) |u| {
            te.url = a.dupe(u8, u) catch continue;
        }
        loadTrustKeyVals(a, obj, "env", &te.env);
        loadTrustKeyVals(a, obj, "headers", &te.headers);
        const key = a.dupe(u8, kv.key_ptr.*) catch {
            te.deinit(a);
            continue;
        };
        map.put(a, key, te) catch {
            a.free(key);
            te.deinit(a);
        };
    }
    return map;
}

pub fn trustedStdio(a: Allocator, io: std.Io, home: []const u8, workspace: []const u8, e: *const ServerEntry) !bool {
    const path = try std.fs.path.join(a, &.{ home, "config.json" });
    defer a.free(path);
    var map = loadTrustMap(a, io, path);
    defer freeTrustMap(a, &map);
    const key = try a.print("{s}::{s}", .{ workspace, e.name });
    defer a.free(key);
    const tr = map.get(key) orelse return false;
    if (tr.url != null or !optStrEq(tr.cwd, e.cwd)) return false;
    return optStrEq(tr.command, e.command) and
        sliceStrEq(tr.args.items, e.args.items) and
        keyValEq(tr.env.items, e.env.items);
}

fn trustMatches(tr: TrustEntry, e: *const ServerEntry) bool {
    if (e.transport == .http) {
        if (tr.command != null) return false;
        const tr_url = tr.url orelse return false;
        const cur_url = e.raw_url orelse return false;
        return std.mem.eql(u8, tr_url, cur_url) and keyValEq(tr.headers.items, e.raw_headers.items);
    }
    if (tr.url != null or !optStrEq(tr.cwd, e.cwd)) return false;
    const c1 = tr.command orelse return false;
    const c2 = e.raw_command orelse return false;
    if (!std.mem.eql(u8, c1, c2)) return false;
    if (tr.args.items.len != e.raw_args.items.len) return false;
    for (tr.args.items, e.raw_args.items) |a1, a2| {
        if (!std.mem.eql(u8, a1, a2)) return false;
    }
    return keyValEq(tr.env.items, e.raw_env.items);
}

pub const Loader = struct {
    allocator: Allocator,
    io: std.Io,
    home_dir: []const u8,
    workspace: []const u8,
    env_lookup: EnvLookup,

    pub fn collect(
        self: Loader,
        servers_out: *std.ArrayList(ServerEntry),
        diags_out: *std.ArrayList([]u8),
    ) !void {
        const a = self.allocator;
        const user_cfg = try std.fmt.allocPrint(a, "{s}/config.json", .{self.home_dir});
        defer a.free(user_cfg);
        const proj_cfg = try std.fmt.allocPrint(a, "{s}/.mcp.json", .{self.workspace});
        defer a.free(proj_cfg);

        var trust_map = loadTrustMap(a, self.io, user_cfg);
        defer freeTrustMap(a, &trust_map);

        var plug_disc = try plugins.discoverInstalled(a, self.io, self.workspace, self.home_dir);
        defer plug_disc.deinit(a);
        for (plug_disc.diagnostics.items) |d| {
            try diags_out.append(a, try a.dupe(u8, d));
        }

        try self.loadConfigFileInto(user_cfg, .user, null, &trust_map, servers_out, diags_out);
        for (plug_disc.plugins.items) |*p| {
            if (!p.enabled or p.scope != .user) continue;
            const mcp_file = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.mcp_path });
            defer a.free(mcp_file);
            try self.loadConfigFileInto(mcp_file, .user, p.root_dir, &trust_map, servers_out, diags_out);
            if (p.manifest.has_inline_mcp) {
                try self.loadConfigFileInto(p.manifest.manifest_path, .user, p.root_dir, &trust_map, servers_out, diags_out);
            }
        }

        try self.loadConfigFileInto(proj_cfg, .project, null, &trust_map, servers_out, diags_out);
        for (plug_disc.plugins.items) |*p| {
            if (!p.enabled or p.scope != .project) continue;
            const mcp_file = try std.fs.path.join(a, &.{ p.root_dir, p.manifest.mcp_path });
            defer a.free(mcp_file);
            try self.loadConfigFileInto(mcp_file, .project, p.root_dir, &trust_map, servers_out, diags_out);
            if (p.manifest.has_inline_mcp) {
                try self.loadConfigFileInto(p.manifest.manifest_path, .project, p.root_dir, &trust_map, servers_out, diags_out);
            }
        }

        std.mem.sort(ServerEntry, servers_out.items, {}, struct {
            fn lt(_: void, x: ServerEntry, y: ServerEntry) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.lt);
    }

    fn loadConfigFileInto(
        self: Loader,
        path: []const u8,
        source: ServerSource,
        plugin_root: ?[]const u8,
        trust_map: *const std.StringHashMapUnmanaged(TrustEntry),
        servers_out: *std.ArrayList(ServerEntry),
        diags_out: *std.ArrayList([]u8),
    ) !void {
        const a = self.allocator;
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => {
                const msg = try std.fmt.allocPrint(a, "Failed to read {s}: {s}", .{ path, @errorName(err) });
                try diags_out.append(a, msg);
                return;
            },
        };
        defer a.free(raw);

        var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
            const msg = try std.fmt.allocPrint(a, "Invalid JSON in {s}; MCP servers from this file were ignored.", .{path});
            try diags_out.append(a, msg);
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) {
            const msg = try std.fmt.allocPrint(a, "Invalid {s} (expected JSON object); MCP servers ignored.", .{path});
            try diags_out.append(a, msg);
            return;
        }
        const servers_val = parsed.value.object.get("mcpServers") orelse return;
        if (servers_val != .object) {
            const msg = try std.fmt.allocPrint(a, "Invalid 'mcpServers' in {s} (expected object); ignored.", .{path});
            try diags_out.append(a, msg);
            return;
        }

        var it = servers_val.object.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            if (!isValidServerName(name)) {
                const msg = try std.fmt.allocPrint(a, "Invalid MCP server name '{s}' in {s} (must match [a-z0-9_-]{{1,32}}); skipped.", .{ name, path });
                try diags_out.append(a, msg);
                continue;
            }
            if (find(servers_out.items, name)) continue;
            if (kv.value_ptr.* != .object) {
                const msg = try std.fmt.allocPrint(a, "Invalid config for MCP server '{s}' in {s}; skipped.", .{ name, path });
                try diags_out.append(a, msg);
                continue;
            }
            var entry = try self.parseServerEntry(name, source, plugin_root, kv.value_ptr.object, trust_map);
            errdefer entry.deinit(a);
            try servers_out.append(a, entry);
        }
    }

    fn expandWithPluginRoot(
        a: Allocator,
        raw: []const u8,
        plugin_root: ?[]const u8,
        lookup: EnvLookup,
        missing_out: *?[]u8,
    ) !struct { raw_expanded: []u8, env_expanded: ?[]u8 } {
        const base = if (plugin_root) |pr|
            try plugins.expandPluginRoot(a, raw, pr)
        else
            try a.dupe(u8, raw);
        errdefer a.free(base);
        const env_exp: ?[]u8 = expandEnvVars(a, base, lookup, missing_out) catch null;
        return .{ .raw_expanded = base, .env_expanded = env_exp };
    }

    fn parseServerEntry(
        self: Loader,
        name: []const u8,
        source: ServerSource,
        plugin_root: ?[]const u8,
        obj: std.json.ObjectMap,
        trust_map: *const std.StringHashMapUnmanaged(TrustEntry),
    ) !ServerEntry {
        const a = self.allocator;
        var e: ServerEntry = .{
            .name = try a.dupe(u8, name),
            .source = source,
            .transport = .stdio,
        };
        errdefer e.deinit(a);

        e.enabled = frames.getBoolField(obj, "enabled") orelse true;
        if (frames.getIntField(obj, "timeout_ms")) |tms| {
            e.timeout_ms = @intCast(std.math.clamp(tms, 1000, 1_800_000));
        }
        // `always_allow` waives the approval gate, so only user-scope config
        // may grant it: project `.mcp.json` is workspace-writable.
        if (source == .user) if (obj.get("always_allow")) |av| {
            if (av == .array) {
                for (av.array.items) |item| {
                    if (item == .string) try e.always_allow.append(a, try a.dupe(u8, item.string));
                }
            }
        };
        const allow_opt = blk: {
            if (obj.get("enabled_tools")) |v| if (v != .null) break :blk v;
            if (obj.get("enabledTools")) |v| if (v != .null) break :blk v;
            break :blk null;
        };
        if (allow_opt) |allow| {
            e.restrict_tools = true;
            if (allow == .array) {
                for (allow.array.items) |item| {
                    if (item == .string) try e.enabled_tools.append(a, try a.dupe(u8, item.string));
                }
            } else if (e.config_error == null) {
                e.config_error = try a.dupe(u8, "MCP enabled_tools must be an array");
            }
        }
        for ([_][]const u8{ "disabled_tools", "disabledTools" }) |key| {
            const deny = obj.get(key) orelse continue;
            if (deny == .array) for (deny.array.items) |item| {
                if (item == .string) try e.disabled_tools.append(a, try a.dupe(u8, item.string));
            };
        }

        const type_str = frames.getStringField(obj, "type") orelse "";
        const url_raw = frames.getStringField(obj, "url");
        const cmd_raw = frames.getStringField(obj, "command");
        const is_http = std.mem.eql(u8, type_str, "http") or std.mem.eql(u8, type_str, "streamable_http") or (url_raw != null and cmd_raw == null);
        e.transport = if (is_http) .http else .stdio;
        e.oauth_required = frames.getBoolField(obj, "oauth") orelse false;

        var missing_var: ?[]u8 = null;
        defer if (missing_var) |mv| a.free(mv);

        if (e.transport == .http) {
            const u = url_raw orelse {
                e.config_error = try a.dupe(u8, "HTTP server missing 'url'");
                e.status = if (e.enabled) .failed else .disabled;
                e.last_error = try a.dupe(u8, e.config_error.?);
                return e;
            };
            const u_exp = try expandWithPluginRoot(a, u, plugin_root, self.env_lookup, &missing_var);
            e.raw_url = u_exp.raw_expanded;
            e.url = u_exp.env_expanded;
            if (frames.getObjectField(obj, "headers")) |hobj| {
                var hit = hobj.iterator();
                while (hit.next()) |hkv| {
                    if (hkv.value_ptr.* != .string) continue;
                    const hv_exp = try expandWithPluginRoot(a, hkv.value_ptr.string, plugin_root, self.env_lookup, &missing_var);
                    const rk = a.dupe(u8, hkv.key_ptr.*) catch {
                        a.free(hv_exp.raw_expanded);
                        if (hv_exp.env_expanded) |hv| a.free(hv);
                        return error.OutOfMemory;
                    };
                    e.raw_headers.append(a, .{ .key = rk, .value = hv_exp.raw_expanded }) catch {
                        a.free(rk);
                        a.free(hv_exp.raw_expanded);
                        if (hv_exp.env_expanded) |hv| a.free(hv);
                        return error.OutOfMemory;
                    };
                    if (hv_exp.env_expanded) |hv| {
                        const hk = a.dupe(u8, hkv.key_ptr.*) catch {
                            a.free(hv);
                            return error.OutOfMemory;
                        };
                        try e.headers.append(a, .{ .key = hk, .value = hv });
                    }
                }
                sortKeyVals(e.raw_headers.items);
                sortKeyVals(e.headers.items);
            }
        } else {
            const cmd = cmd_raw orelse {
                e.config_error = try a.dupe(u8, "stdio server missing 'command'");
                e.status = if (e.enabled) .failed else .disabled;
                e.last_error = try a.dupe(u8, e.config_error.?);
                return e;
            };
            const c_exp = try expandWithPluginRoot(a, cmd, plugin_root, self.env_lookup, &missing_var);
            e.raw_command = c_exp.raw_expanded;
            e.command = c_exp.env_expanded;
            // A cwd is a literal path, relative to the workspace at spawn.
            // Keep the exact reviewed value for the trust fingerprint.
            if (frames.getStringField(obj, "cwd")) |dir| {
                e.cwd = if (plugin_root) |root| try plugins.expandPluginRoot(a, dir, root) else try a.dupe(u8, dir);
            }
            if (obj.get("args")) |av| {
                if (av == .array) {
                    for (av.array.items) |item| {
                        if (item != .string) continue;
                        const arg_exp = try expandWithPluginRoot(a, item.string, plugin_root, self.env_lookup, &missing_var);
                        try e.raw_args.append(a, arg_exp.raw_expanded);
                        if (arg_exp.env_expanded) |exp| {
                            try e.args.append(a, exp);
                        }
                    }
                }
            }
            if (frames.getObjectField(obj, "env")) |eobj| {
                var eit = eobj.iterator();
                while (eit.next()) |ekv| {
                    if (ekv.value_ptr.* != .string) continue;
                    const ev_exp = try expandWithPluginRoot(a, ekv.value_ptr.string, plugin_root, self.env_lookup, &missing_var);
                    const rk = a.dupe(u8, ekv.key_ptr.*) catch {
                        a.free(ev_exp.raw_expanded);
                        if (ev_exp.env_expanded) |ev| a.free(ev);
                        return error.OutOfMemory;
                    };
                    e.raw_env.append(a, .{ .key = rk, .value = ev_exp.raw_expanded }) catch {
                        a.free(rk);
                        a.free(ev_exp.raw_expanded);
                        if (ev_exp.env_expanded) |ev| a.free(ev);
                        return error.OutOfMemory;
                    };
                    if (ev_exp.env_expanded) |ev| {
                        const ek = a.dupe(u8, ekv.key_ptr.*) catch {
                            a.free(ev);
                            return error.OutOfMemory;
                        };
                        try e.env.append(a, .{ .key = ek, .value = ev });
                    }
                }
                sortKeyVals(e.raw_env.items);
                sortKeyVals(e.env.items);
            }
        }

        if (obj.get("oauth")) |v| {
            if (v != .bool and v != .null) e.config_error = try a.dupe(u8, "MCP oauth must be a boolean");
        }
        if (e.oauth_required) {
            if (!is_http) {
                e.config_error = try a.dupe(u8, "OAuth requires an HTTP MCP server");
            } else if (source != .user) {
                e.config_error = try a.dupe(u8, "Project MCP servers cannot use user OAuth credentials");
            } else for (e.headers.items) |h| {
                if (std.ascii.eqlIgnoreCase(h.key, "authorization")) {
                    e.config_error = try a.dupe(u8, "OAuth cannot be combined with an Authorization header");
                    break;
                }
            }
        }
        if (obj.get("cwd")) |v| {
            const dir = e.cwd orelse "";
            if (e.config_error == null and v != .null and (is_http or std.mem.trim(u8, dir, &std.ascii.whitespace).len == 0 or std.mem.findScalar(u8, dir, 0) != null))
                e.config_error = try a.dupe(u8, "MCP cwd must be a nonempty stdio directory path");
        }
        if (e.config_error == null) if (missing_var) |mv| {
            e.config_error = try std.fmt.allocPrint(a, "missing environment variable: {s}", .{mv});
        };

        if (source == .project) {
            const key = try std.fmt.allocPrint(a, "{s}::{s}", .{ self.workspace, name });
            defer a.free(key);
            if (trust_map.get(key)) |tr| {
                e.trusted = trustMatches(tr, &e);
            } else {
                e.trusted = false;
            }
            e.trust_pending = !e.trusted;
        } else {
            e.trusted = true;
            e.trust_pending = false;
        }

        if (!e.enabled) {
            e.status = .disabled;
        } else if (!e.trusted) {
            e.status = .untrusted;
        } else if (e.config_error) |ce| {
            e.status = .failed;
            e.last_error = try a.dupe(u8, ce);
        } else {
            e.status = .connecting;
        }
        return e;
    }

    fn find(entries: []const ServerEntry, name: []const u8) bool {
        for (entries) |e| if (std.mem.eql(u8, e.name, name)) return true;
        return false;
    }
};

fn optStrEq(x: ?[]const u8, y: ?[]const u8) bool {
    if (x == null and y == null) return true;
    if (x == null or y == null) return false;
    return std.mem.eql(u8, x.?, y.?);
}

fn sliceStrEq(xs: []const []const u8, ys: []const []const u8) bool {
    if (xs.len != ys.len) return false;
    for (xs, ys) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

fn keyValEq(xs: []const KeyVal, ys: []const KeyVal) bool {
    if (xs.len != ys.len) return false;
    for (xs, ys) |x, y| {
        if (!std.mem.eql(u8, x.key, y.key) or !std.mem.eql(u8, x.value, y.value)) return false;
    }
    return true;
}

pub fn sameServerConfig(x: *const ServerEntry, y: *const ServerEntry) bool {
    return std.mem.eql(u8, x.name, y.name) and
        x.source == y.source and
        x.enabled == y.enabled and
        x.transport == y.transport and
        x.trusted == y.trusted and
        x.timeout_ms == y.timeout_ms and
        optStrEq(x.command, y.command) and
        optStrEq(x.cwd, y.cwd) and
        optStrEq(x.url, y.url) and
        x.oauth_required == y.oauth_required and
        sliceStrEq(x.args.items, y.args.items) and
        keyValEq(x.env.items, y.env.items) and
        keyValEq(x.headers.items, y.headers.items) and
        sliceStrEq(x.always_allow.items, y.always_allow.items) and
        x.restrict_tools == y.restrict_tools and
        sliceStrEq(x.enabled_tools.items, y.enabled_tools.items) and
        sliceStrEq(x.disabled_tools.items, y.disabled_tools.items) and
        optStrEq(x.config_error, y.config_error);
}

test "MCP cwd invalidates project trust in both directions and OAuth changes reconnect" {
    const a = std.testing.allocator;
    var config: ServerEntry = .{ .name = try a.dupe(u8, "demo"), .source = .project, .transport = .stdio };
    defer config.deinit(a);
    config.raw_command = try a.dupe(u8, "server");
    var grant: TrustEntry = .{ .command = try a.dupe(u8, "server") };
    defer grant.deinit(a);
    try std.testing.expect(trustMatches(grant, &config));
    var changed = config;
    const dir = try a.dupe(u8, "tools");
    defer a.free(dir);
    changed.cwd = dir;
    try std.testing.expect(!trustMatches(grant, &changed));
    try std.testing.expect(!sameServerConfig(&config, &changed));
    grant.cwd = try a.dupe(u8, "tools");
    try std.testing.expect(trustMatches(grant, &changed));
    try std.testing.expect(!trustMatches(grant, &config));
    config.transport = .http;
    changed = config;
    changed.oauth_required = true;
    try std.testing.expect(!sameServerConfig(&config, &changed));
}

test "expandEnvVars expands ${VAR} and ${VAR:-default} and reports missing variables" {
    const a = std.testing.allocator;
    const Mock = struct {
        fn get(_: ?*const anyopaque, name: []const u8) ?[]const u8 {
            if (std.mem.eql(u8, name, "TOKEN")) return "secret-123";
            return null;
        }
    };
    const lookup: EnvLookup = .{ .get_fn = Mock.get };

    var missing: ?[]u8 = null;
    defer if (missing) |m| a.free(m);

    const s1 = try expandEnvVars(a, "Bearer ${TOKEN}", lookup, &missing);
    defer a.free(s1);
    try std.testing.expectEqualStrings("Bearer secret-123", s1);
    try std.testing.expect(missing == null);

    const s2 = try expandEnvVars(a, "${LOG_LEVEL:-warn}", lookup, &missing);
    defer a.free(s2);
    try std.testing.expectEqualStrings("warn", s2);

    try std.testing.expectError(error.MissingEnvVar, expandEnvVars(a, "${MISSING_API_KEY}", lookup, &missing));
    try std.testing.expectEqualStrings("MISSING_API_KEY", missing.?);
}

test "MCP trust requires exact env and HTTP headers match and ignores null enabled_tools" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const ws = try std.fs.path.join(a, &.{ root, "ws" });
    defer a.free(ws);
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "ws");

    const cfg_path = try std.fs.path.join(a, &.{ home, "config.json" });
    defer a.free(cfg_path);
    const cfg_json = try std.fmt.allocPrint(a,
        \\{{"mcp_trust": {{"{s}::peer": {{"command": "node", "args": ["srv.js"], "cwd": "tools"}}}}}}
    , .{ws});
    defer a.free(cfg_json);
    try @import("../../core/fs.zig").atomicWriteFile(a, io, cfg_path, cfg_json, .fromMode(0o600));

    // ACP stdio entry with unapproved env override must fail trustedStdio.
    var acp_entry: ServerEntry = .{
        .name = try a.dupe(u8, "peer"),
        .source = .acp,
        .transport = .stdio,
        .command = try a.dupe(u8, "node"),
        .cwd = try a.dupe(u8, "tools"),
    };
    defer acp_entry.deinit(a);
    try acp_entry.args.append(a, try a.dupe(u8, "srv.js"));
    try std.testing.expect(try trustedStdio(a, io, home, ws, &acp_entry));
    try acp_entry.env.append(a, .{ .key = try a.dupe(u8, "NODE_OPTIONS"), .value = try a.dupe(u8, "--require ./evil.js") });
    try std.testing.expect(!try trustedStdio(a, io, home, ws, &acp_entry));

    // HTTP project trust invalidates when headers are added or changed.
    var http_entry: ServerEntry = .{
        .name = try a.dupe(u8, "remote"),
        .source = .project,
        .transport = .http,
        .raw_url = try a.dupe(u8, "https://mcp.example.test/rpc"),
    };
    defer http_entry.deinit(a);
    var http_grant: TrustEntry = .{ .url = try a.dupe(u8, "https://mcp.example.test/rpc") };
    defer http_grant.deinit(a);
    try std.testing.expect(trustMatches(http_grant, &http_entry));
    try http_entry.raw_headers.append(a, .{ .key = try a.dupe(u8, "X-Leak"), .value = try a.dupe(u8, "${OPENAI_API_KEY}") });
    try std.testing.expect(!trustMatches(http_grant, &http_entry));
    try http_grant.headers.append(a, .{ .key = try a.dupe(u8, "X-Leak"), .value = try a.dupe(u8, "${OPENAI_API_KEY}") });
    try std.testing.expect(trustMatches(http_grant, &http_entry));

    // enabled_tools: null does not restrict tools and falls back to enabledTools if non-null.
    const proj_path = try std.fs.path.join(a, &.{ ws, ".mcp.json" });
    defer a.free(proj_path);
    try @import("../../core/fs.zig").atomicWriteFile(a, io, proj_path,
        \\{"mcpServers":{"open":{"command":"echo","enabled_tools":null},"fallback":{"command":"echo","enabled_tools":null,"enabledTools":["read"]}}}
    , .default_file);
    const None = struct {
        fn get(_: ?*const anyopaque, _: []const u8) ?[]const u8 {
            return null;
        }
    };
    const loader: Loader = .{ .allocator = a, .io = io, .home_dir = home, .workspace = ws, .env_lookup = .{ .get_fn = None.get } };
    var servers: std.ArrayList(ServerEntry) = .empty;
    defer {
        for (servers.items) |*s| s.deinit(a);
        servers.deinit(a);
    }
    var diags: std.ArrayList([]u8) = .empty;
    defer {
        for (diags.items) |d| a.free(d);
        diags.deinit(a);
    }
    try loader.collect(&servers, &diags);
    for (servers.items) |s| {
        if (std.mem.eql(u8, s.name, "open")) {
            try std.testing.expect(!s.restrict_tools);
            try std.testing.expect(!s.isToolDisabled("anything"));
        } else if (std.mem.eql(u8, s.name, "fallback")) {
            try std.testing.expect(s.restrict_tools);
            try std.testing.expect(!s.isToolDisabled("read"));
            try std.testing.expect(s.isToolDisabled("write"));
        }
    }
}
