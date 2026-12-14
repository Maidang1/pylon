//! User MCP configuration management. Mutations share the package/store lock;
//! parsing and display never resolve credentials from the CLI environment.
const std = @import("std");
const core = @import("../../../core/protocol/management.zig");
const store = @import("manage_store.zig");
const Value = std.json.Value;
const eq = core.eq;

pub const help =
    \\Usage:
    \\  pylon-agent mcp add <name> [--force] [--cwd DIR] [--env CHILD=SOURCE] -- <command> [args...]
    \\  pylon-agent mcp add <name> [--force] --url <http(s)://...> [--bearer-token-env-var NAME | --oauth] [--header 'Name: value']
    \\  pylon-agent mcp login <name> [--scopes SCOPES] [--client-id ID] [--port PORT] [--no-browser]
    \\  pylon-agent mcp logout <name>
    \\  pylon-agent mcp list
    \\  pylon-agent mcp get <name>
    \\  pylon-agent mcp remove <name>
    \\
    \\Repeat --env or --header to set multiple values. SOURCE and the bearer token are read from the daemon environment.
    \\--cwd sets the stdio process directory. Relative paths start at the active workspace.
    \\--oauth requires a matching login. Run 'pylon-agent mcp login <name>' after registration.
    \\Adding, replacing or removing a server clears any stored OAuth grant for that name.
    \\Names must match [a-z0-9_-]{1,32}. --force replaces the whole server definition.
;
const reload_hint = "Restart pylond with 'pylon-agent daemon restart' to apply this change to already-open workspaces.";
const url_error = "--url requires an HTTP(S) URL without embedded credentials.";

fn serverName(ctx: *core.Context, value: []const u8) ![]const u8 {
    if (value.len > 0 and value.len <= 32) valid: {
        for (value) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-')) break :valid;
        return value;
    }
    return ctx.fail("MCP server names must match [a-z0-9_-]{1,32}.");
}

fn envName(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) return false;
    for (value[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

// String.trim() in the previous CLI also accepts ECMAScript Unicode whitespace.
fn trim(value: []const u8) []const u8 {
    var first: ?usize = null;
    var end: usize = 0;
    var i: usize = 0;
    while (i < value.len) {
        const n = std.unicode.utf8ByteSequenceLength(value[i]) catch 1;
        const size = @min(n, value.len - i);
        const c = std.unicode.utf8Decode(value[i..][0..size]) catch value[i];
        const whitespace = switch (c) {
            0x09...0x0d, 0x20, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0xfeff => true,
            else => false,
        };
        if (!whitespace) {
            if (first == null) first = i;
            end = i + size;
        }
        i += size;
    }
    return if (first) |start| value[start..end] else value[0..0];
}

/// Validate HTTP URL authority, not the path/query (URL.parse allows spaces and
/// unescaped Unicode there). Keep the original URL when writing the definition.
fn validUrl(ctx: *core.Context, value: []const u8) !bool {
    const start: usize = if (std.ascii.startsWithIgnoreCase(value, "https://")) 8 else if (std.ascii.startsWithIgnoreCase(value, "http://")) 7 else return false;
    // WHATWG HTTP URLs strip tabs/newlines, ignore extra authority slashes, and
    // treat backslashes as slashes. An empty userinfo marker is not a credential.
    var cleaned: std.ArrayList(u8) = .empty;
    for (value[start..]) |c| if (c != '\t' and c != '\r' and c != '\n') try cleaned.append(ctx.allocator, c);
    var authority = cleaned.items;
    while (authority.len > 0 and authority[authority.len - 1] <= 0x20) authority = authority[0 .. authority.len - 1];
    while (authority.len > 0 and (authority[0] == '/' or authority[0] == '\\')) authority = authority[1..];
    authority = authority[0 .. std.mem.findAny(u8, authority, "/\\?#") orelse authority.len];
    if (std.mem.findLast(u8, authority, "@")) |at| {
        if (at != 0 and !(at == 1 and authority[0] == ':')) return false;
        authority = authority[at + 1 ..];
    }
    if (authority.len == 0) return false;
    var host: []const u8 = authority;
    var port: ?[]const u8 = null;
    if (authority[0] == '[') {
        const close = std.mem.findScalar(u8, authority, ']') orelse return false;
        _ = std.Io.net.Ip6Address.parse(authority[1..close], 0) catch return false;
        if (close + 1 < authority.len) {
            if (authority[close + 1] != ':') return false;
            port = authority[close + 2 ..];
        }
    } else {
        if (std.mem.findScalar(u8, authority, ':')) |colon| {
            host = authority[0..colon];
            port = authority[colon + 1 ..];
        }
        const decoded = try ctx.allocator.dupe(u8, host);
        host = std.Uri.percentDecodeInPlace(decoded);
        if (host.len == 0 or !std.unicode.utf8ValidateSlice(host)) return false;
        for (host) |c| if (c <= 0x20 or c == 0x7f or std.mem.findScalar(u8, "#%/:<>?@[\\]^|", c) != null) return false;
        // IDNA rejects Unicode spacing/control characters too, including when
        // percent-encoded. Checking ASCII bytes alone silently accepts bad hosts.
        var codepoints = (std.unicode.Utf8View.init(host) catch unreachable).iterator();
        while (codepoints.nextCodepoint()) |c| switch (c) {
            0x80...0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => return false,
            else => {},
        };
        if (!validIpv4Host(host)) return false;
    }
    if (port) |p| {
        for (p) |c| if (!std.ascii.isDigit(c)) return false;
        if (p.len > 0) _ = std.fmt.parseInt(u16, p, 10) catch return false;
    }
    return true;
}

// A numeric last domain label makes URL.parse apply its IPv4-number rules,
// including abbreviated, hexadecimal and octal forms (e.g. http://127.1).
fn validIpv4Host(host: []const u8) bool {
    const name = if (std.mem.endsWith(u8, host, ".")) host[0 .. host.len - 1] else host;
    const last = name[(if (std.mem.findLast(u8, name, ".")) |i| i + 1 else 0)..];
    var numeric = last.len > 0;
    for (last) |c| if (!std.ascii.isDigit(c)) {
        numeric = false;
    };
    if (!numeric and ipv4Number(last) == null) return true;
    var parts = std.mem.splitScalar(u8, name, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (count > 4) return false;
        const n = ipv4Number(part) orelse return false;
        if (parts.peek() != null) {
            if (n > 255) return false;
        } else if (n >= (@as(u64, 1) << @as(u6, @intCast(8 * (5 - count))))) return false;
    }
    return true;
}
fn ipv4Number(part: []const u8) ?u64 {
    if (part.len == 0) return null;
    var digits = part;
    const base: u8 = if (std.ascii.startsWithIgnoreCase(digits, "0x")) blk: {
        digits = digits[2..];
        break :blk 16;
    } else if (digits.len > 1 and digits[0] == '0') blk: {
        digits = digits[1..];
        break :blk 8;
    } else 10;
    if (digits.len == 0) return 0;
    for (digits) |c| if (!std.ascii.isHex(c)) return null;
    return std.fmt.parseInt(u64, digits, base) catch |err| switch (err) {
        error.Overflow => std.math.maxInt(u64),
        error.InvalidCharacter => null,
    };
}

fn addHeader(ctx: *core.Context, headers: *Value, name: []const u8, value: []const u8) !void {
    var valid = name.len > 0 and std.mem.findAny(u8, value, "\r\n") == null;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "!#$%&'*+.^_`|~-", c) != null)) {
        valid = false;
    };
    if (!valid) return ctx.fail("Invalid HTTP header. Use --header 'Name: value'.");
    const key = try std.ascii.allocLowerString(ctx.allocator, name);
    for ([_][]const u8{ "content-type", "accept", "mcp-session-id", "mcp-protocol-version" }) |reserved| {
        if (eq(key, reserved)) return store.fail(ctx, "pylond sets the {s} header for the MCP transport.", .{name});
    }
    if (headers.object.contains(key)) return store.fail(ctx, "Duplicate HTTP header: {s}", .{name});
    try store.put(ctx, headers, key, store.string(value));
}

const Add = struct { force: bool, config: Value };
fn addOptions(ctx: *core.Context, args: []const []const u8) !Add {
    var separator: usize = args.len;
    for (args, 0..) |arg, i| if (eq(arg, "--")) {
        separator = i;
        break;
    };
    const options = args[0..separator];
    const command: ?[]const []const u8 = if (separator < args.len) args[separator + 1 ..] else null;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var env = store.object();
    var headers = store.object();
    var url: ?[]const u8 = null;
    var cwd: ?[]const u8 = null;
    var oauth = false;
    var force = false;
    var i: usize = 0;
    while (i < options.len) : (i += 1) {
        const flag = options[i];
        if (!eq(flag, "--header") and !eq(flag, "--env") and seen.contains(flag)) return store.fail(ctx, "Duplicate option: {s}", .{flag});
        try seen.put(ctx.allocator, flag, {});
        if (eq(flag, "--force")) {
            force = true;
            continue;
        }
        if (eq(flag, "--oauth")) {
            oauth = true;
            continue;
        }
        if (!eq(flag, "--env") and !eq(flag, "--header") and !eq(flag, "--bearer-token-env-var") and !eq(flag, "--url") and !eq(flag, "--cwd"))
            return store.fail(ctx, "Unknown MCP add option: {s}. See 'pylon-agent mcp --help'.", .{flag});
        i += 1;
        if (i >= options.len or options[i].len == 0 or std.mem.startsWith(u8, options[i], "--")) return store.fail(ctx, "{s} requires a value.", .{flag});
        const value = options[i];
        if (eq(flag, "--cwd")) {
            if (trim(value).len == 0) return ctx.fail("--cwd requires a value.");
            cwd = value;
        } else if (eq(flag, "--url")) {
            if (!try validUrl(ctx, value)) return ctx.fail(url_error);
            url = value;
        } else if (eq(flag, "--bearer-token-env-var")) {
            if (!envName(value)) return store.fail(ctx, "{s} requires an environment variable name.", .{flag});
            try addHeader(ctx, &headers, "authorization", try std.fmt.allocPrint(ctx.allocator, "Bearer ${{{s}}}", .{value}));
        } else if (eq(flag, "--header")) {
            const colon = std.mem.findScalar(u8, value, ':') orelse return ctx.fail("Use --header 'Name: value'.");
            if (colon == 0) return ctx.fail("Use --header 'Name: value'.");
            try addHeader(ctx, &headers, trim(value[0..colon]), trim(value[colon + 1 ..]));
        } else {
            const equal = std.mem.findScalar(u8, value, '=') orelse return ctx.fail("--env requires CHILD=SOURCE, both environment variable names.");
            const child = value[0..equal];
            const source = value[equal + 1 ..];
            if (!envName(child) or !envName(source)) return ctx.fail("--env requires CHILD=SOURCE, both environment variable names.");
            if (env.object.contains(child)) return store.fail(ctx, "Duplicate child environment variable: {s}", .{child});
            try store.put(ctx, &env, child, store.string(try std.fmt.allocPrint(ctx.allocator, "${{{s}}}", .{source})));
        }
    }
    var config = store.object();
    if (command) |argv| {
        if (argv.len == 0 or trim(argv[0]).len == 0) return ctx.fail("A stdio command is required after --.");
        if (oauth) return ctx.fail("--oauth requires an HTTP server with --url.");
        if (url != null or headers.object.count() > 0) return ctx.fail("Use --url and header options only for HTTP servers.");
        try store.put(ctx, &config, "type", store.string("stdio"));
        try store.put(ctx, &config, "command", store.string(argv[0]));
        var child_args: std.array_list.Managed(Value) = .init(ctx.allocator);
        for (argv[1..]) |arg| try child_args.append(store.string(arg));
        try store.put(ctx, &config, "args", .{ .array = child_args });
        if (cwd) |dir| try store.put(ctx, &config, "cwd", store.string(dir));
        if (env.object.count() > 0) try store.put(ctx, &config, "env", env);
    } else {
        if (cwd != null) return ctx.fail("--cwd requires a stdio command after --.");
        if (oauth and url == null) return ctx.fail("--oauth requires an HTTP server with --url.");
        if (oauth and seen.contains("--bearer-token-env-var")) return ctx.fail("--oauth and --bearer-token-env-var cannot be combined.");
        if (oauth and headers.object.contains("authorization")) return ctx.fail("--oauth cannot be combined with an Authorization header.");
        if (url == null or env.object.count() > 0) return ctx.fail("Use --url for HTTP, or [--env CHILD=SOURCE] -- <command> [args...] for stdio.");
        try store.put(ctx, &config, "type", store.string("http"));
        try store.put(ctx, &config, "url", store.string(url.?));
        if (oauth) try store.put(ctx, &config, "oauth", .{ .bool = true });
        if (headers.object.count() > 0) try store.put(ctx, &config, "headers", headers);
    }
    return .{ .force = force, .config = config };
}

const Servers = struct { config: Value, servers: Value };
fn readServers(ctx: *core.Context, path: []const u8) !Servers {
    const config = try store.readObject(ctx, path);
    const servers = config.object.get("mcpServers") orelse store.object();
    if (servers != .object) return store.fail(ctx, "Expected mcpServers to be a JSON object in {s}", .{path});
    return .{ .config = config, .servers = servers };
}
fn transport(entry: Value) []const u8 {
    if (entry != .object) return "invalid";
    const kind = core.text(entry, "type");
    return if (eq(kind, "http") or eq(kind, "streamable_http") or (entry.object.contains("url") and !entry.object.contains("command"))) "http" else "stdio";
}
fn reference(value: []const u8) bool {
    const s = if (std.mem.startsWith(u8, value, "Bearer ")) value[7..] else value;
    return s.len >= 4 and std.mem.startsWith(u8, s, "${") and s[s.len - 1] == '}' and envName(s[2 .. s.len - 1]);
}
fn displayEntry(ctx: *core.Context, entry: Value) !Value {
    if (entry != .object) return entry;
    var result = store.object();
    var iter = entry.object.iterator();
    while (iter.next()) |item| {
        const key = item.key_ptr.*;
        var value = item.value_ptr.*;
        if ((eq(key, "env") or eq(key, "headers")) and value == .object) {
            var redacted = store.object();
            var fields = value.object.iterator();
            while (fields.next()) |field| {
                const v = field.value_ptr.*;
                try store.put(ctx, &redacted, field.key_ptr.*, if (v == .string and reference(v.string)) v else store.string("[redacted]"));
            }
            value = redacted;
        }
        try store.put(ctx, &result, key, value);
    }
    return result;
}
pub fn run(ctx: *core.Context, args: []const []const u8) ![]const u8 {
    const path = try store.join(ctx, &.{ ctx.paths.home, "config.json" });
    const action = if (args.len > 0) args[0] else "";
    if (eq(action, "login") or eq(action, "logout")) {
        if (args.len < 2 or (eq(action, "logout") and args.len != 2)) return ctx.fail(help);
        const name = try serverName(ctx, args[1]);
        const oauth = @import("../../../core/oauth_helper.zig");
        const credentials = try oauth.credentialPath(ctx.allocator, ctx.paths.home, name);
        const url: []const u8 = if (eq(action, "login")) blk: {
            const data = try readServers(ctx, path);
            const entry = data.servers.object.get(name) orelse return ctx.fail("Unknown user MCP server");
            if (!eq(transport(entry), "http")) return ctx.fail("OAuth requires an HTTP MCP server");
            break :blk core.text(entry, "url");
        } else "";
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(ctx.allocator, &.{ "python3", "-I", "-c", oauth.script, action, credentials, url });
        try argv.appendSlice(ctx.allocator, args[2..]);
        var child = try std.process.spawn(ctx.io, .{ .argv = argv.items, .stdin = .inherit, .stdout = .inherit, .stderr = .inherit });
        if (!(try child.wait(ctx.io)).success()) return ctx.fail("MCP OAuth command failed");
        if (eq(action, "logout")) return "Local OAuth credentials removed.";
        return "Authorized. Reconnect the server in /mcp.";
    }
    if (eq(action, "list") and args.len == 1) {
        const data = try readServers(ctx, path);
        if (data.servers.object.count() == 0) return "No user-configured MCP servers.";
        const names = try ctx.allocator.dupe([]const u8, data.servers.object.keys());
        std.mem.sort([]const u8, names, {}, store.utf16Less);
        var lines: std.ArrayList([]const u8) = .empty;
        for (names) |name| try lines.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "{s}: {s}", .{ name, transport(data.servers.object.get(name).?) }));
        return std.mem.join(ctx.allocator, "\n", lines.items);
    }
    if (!eq(action, "add") and !((eq(action, "get") or eq(action, "remove")) and args.len == 2)) return ctx.fail(help);
    const name = try serverName(ctx, if (args.len > 1) args[1] else "");
    if (eq(action, "get")) {
        const data = try readServers(ctx, path);
        const entry = data.servers.object.get(name) orelse return store.fail(ctx, "User MCP server \"{s}\" was not found.", .{name});
        var result = store.object();
        try store.put(ctx, &result, name, try displayEntry(ctx, entry));
        return store.json(ctx, result, true);
    }
    const add: ?Add = if (eq(action, "add")) try addOptions(ctx, args[2..]) else null;
    const lock = try store.lock(ctx, ctx.paths.home);
    defer lock.deinit();
    var data = try readServers(ctx, path);
    const exists = data.servers.object.contains(name);
    const verb: []const u8 = if (add) |parsed| blk: {
        if (exists and !parsed.force) return store.fail(ctx, "User MCP server \"{s}\" already exists. Use --force to replace it.", .{name});
        try store.put(ctx, &data.servers, name, parsed.config);
        break :blk if (exists) "Replaced" else "Added";
    } else blk: {
        if (!exists) return store.fail(ctx, "User MCP server \"{s}\" was not found.", .{name});
        _ = data.servers.object.orderedRemove(name);
        break :blk "Removed";
    };
    try store.put(ctx, &data.config, "mcpServers", data.servers);
    try store.writeObject(ctx, path, data.config);
    @import("../../../core/oauth_helper.zig").discardGrant(ctx.allocator, ctx.io, ctx.paths.home, name) catch |err|
        return store.fail(ctx, "MCP configuration saved, but clearing the old grant failed ({s}). Run 'pylon-agent mcp logout {s}'.", .{ @errorName(err), name });
    const login_hint = if (add != null and add.?.config.object.contains("oauth"))
        try ctx.allocator.print("Run 'pylon-agent mcp login {s}' to authorize this server.\n", .{name})
    else
        "";
    return ctx.allocator.print("{s} user MCP server \"{s}\".\n{s}{s}", .{ verb, name, login_hint, reload_hint });
}

fn testContext(a: std.mem.Allocator) core.Context {
    return .{ .allocator = a, .io = std.testing.io, .env = undefined, .paths = .{ .home = "", .workspace = "" }, .mute_errors = true };
}

test "MCP parser preserves stdio argv and deferred environment references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    const add = try addOptions(&ctx, &.{ "--force", "--env", "TOKEN=SOURCE", "--env", "_x=X_2", "--", " node ", "--help", "", "two words", "--" });
    try std.testing.expect(add.force);
    try std.testing.expectEqualStrings(
        "{\"type\":\"stdio\",\"command\":\" node \",\"args\":[\"--help\",\"\",\"two words\",\"--\"],\"env\":{\"TOKEN\":\"${SOURCE}\",\"_x\":\"${X_2}\"}}",
        try store.json(&ctx, add.config, false),
    );
    const minimal = try addOptions(&ctx, &.{ "--", "node" });
    try std.testing.expect(!minimal.force);
    try std.testing.expectEqualStrings("{\"type\":\"stdio\",\"command\":\"node\",\"args\":[]}", try store.json(&ctx, minimal.config, false));
}

test "MCP parser normalizes headers but preserves URL and bearer reference" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    const add = try addOptions(&ctx, &.{ "--url", "HTTPS://Example.test:443/mcp?q=x", "--bearer-token-env-var", "_TOKEN2", "--header", " X-Team : dev:tools ", "--header", "X-Empty:" });
    try std.testing.expectEqualStrings("{\"type\":\"http\",\"url\":\"HTTPS://Example.test:443/mcp?q=x\",\"headers\":{\"authorization\":\"Bearer ${_TOKEN2}\",\"x-team\":\"dev:tools\",\"x-empty\":\"\"}}", try store.json(&ctx, add.config, false));
    const minimal = try addOptions(&ctx, &.{ "--url", "http://localhost:3000" });
    try std.testing.expect(!minimal.config.object.contains("headers"));
}

test "MCP registration preserves a relative cwd, child flags and an explicit OAuth requirement" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    const local = try addOptions(&ctx, &.{ "--cwd", "dir with spaces", "--env", "API=SOURCE", "--", "node", "--cwd", "child", "--oauth" });
    try std.testing.expectEqualStrings("dir with spaces", core.text(local.config, "cwd"));
    try std.testing.expectEqualStrings("[\"--cwd\",\"child\",\"--oauth\"]", try store.json(&ctx, core.field(local.config, "args"), false));
    const remote = try addOptions(&ctx, &.{ "--url", "https://example.org/mcp", "--oauth", "--header", "X-Team: docs" });
    try std.testing.expect(core.field(remote.config, "oauth").bool);
    try std.testing.expect(!remote.config.object.contains("cwd"));
    try std.testing.expect(!core.field(remote.config, "headers").object.contains("authorization"));
}

test "MCP parser errors retain their specific diagnostics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    const Case = struct { args: []const []const u8, message: []const u8 };
    for ([_]Case{
        .{ .args = &.{ "--cwd", "--", "node" }, .message = "--cwd requires a value." },
        .{ .args = &.{ "--cwd", "a", "--cwd", "b", "--", "node" }, .message = "Duplicate option: --cwd" },
        .{ .args = &.{ "--cwd", "a", "--url", "https://test" }, .message = "--cwd requires a stdio command after --." },
        .{ .args = &.{ "--oauth", "--oauth" }, .message = "Duplicate option: --oauth" },
        .{ .args = &.{ "--oauth", "--", "node" }, .message = "--oauth requires an HTTP server with --url." },
        .{ .args = &.{ "--oauth", "--url", "https://test", "--bearer-token-env-var", "TOKEN" }, .message = "--oauth and --bearer-token-env-var cannot be combined." },
        .{ .args = &.{ "--header", "Authorization: key", "--url", "https://test", "--oauth" }, .message = "--oauth cannot be combined with an Authorization header." },
        .{ .args = &.{ "--force", "--force" }, .message = "Duplicate option: --force" },
        .{ .args = &.{ "--url", "https://test", "--url", "https://test" }, .message = "Duplicate option: --url" },
        .{ .args = &.{ "--bearer-token-env-var", "X", "--bearer-token-env-var", "Y" }, .message = "Duplicate option: --bearer-token-env-var" },
        .{ .args = &.{"--wat"}, .message = "Unknown MCP add option: --wat. See 'pylon-agent mcp --help'." },
        .{ .args = &.{"--url"}, .message = "--url requires a value." },
        .{ .args = &.{ "--header", "" }, .message = "--header requires a value." },
        .{ .args = &.{ "--env", "--force" }, .message = "--env requires a value." },
        .{ .args = &.{ "--bearer-token-env-var", "2X" }, .message = "--bearer-token-env-var requires an environment variable name." },
        .{ .args = &.{ "--header", "missing colon" }, .message = "Use --header 'Name: value'." },
        .{ .args = &.{ "--header", ": value" }, .message = "Use --header 'Name: value'." },
        .{ .args = &.{ "--header", "Bad Name: value" }, .message = "Invalid HTTP header. Use --header 'Name: value'." },
        .{ .args = &.{ "--header", "X: one\r\ntwo" }, .message = "Invalid HTTP header. Use --header 'Name: value'." },
        .{ .args = &.{ "--header", "Accept: value" }, .message = "pylond sets the Accept header for the MCP transport." },
        .{ .args = &.{ "--header", "X-Key: first", "--header", "x-KEY: second" }, .message = "Duplicate HTTP header: x-KEY" },
        .{ .args = &.{ "--bearer-token-env-var", "X", "--header", "Authorization: value" }, .message = "Duplicate HTTP header: Authorization" },
        .{ .args = &.{ "--header", "Authorization: value", "--bearer-token-env-var", "X" }, .message = "Duplicate HTTP header: authorization" },
        .{ .args = &.{ "--env", "X=Y=Z" }, .message = "--env requires CHILD=SOURCE, both environment variable names." },
        .{ .args = &.{ "--env", "X=" }, .message = "--env requires CHILD=SOURCE, both environment variable names." },
        .{ .args = &.{ "--env", "X-Y=Z" }, .message = "--env requires CHILD=SOURCE, both environment variable names." },
        .{ .args = &.{ "--env", "X=Y", "--env", "X=Z" }, .message = "Duplicate child environment variable: X" },
        .{ .args = &.{"--"}, .message = "A stdio command is required after --." },
        .{ .args = &.{ "--", " \t\xc2\xa0" }, .message = "A stdio command is required after --." },
        .{ .args = &.{ "--url", "https://test", "--", "node" }, .message = "Use --url and header options only for HTTP servers." },
        .{ .args = &.{ "--header", "X: value", "--", "node" }, .message = "Use --url and header options only for HTTP servers." },
        .{ .args = &.{}, .message = "Use --url for HTTP, or [--env CHILD=SOURCE] -- <command> [args...] for stdio." },
        .{ .args = &.{ "--url", "https://test", "--env", "X=Y" }, .message = "Use --url for HTTP, or [--env CHILD=SOURCE] -- <command> [args...] for stdio." },
    }) |case| {
        try std.testing.expectError(error.CommandFailed, addOptions(&ctx, case.args));
        try std.testing.expectEqualStrings(case.message, ctx.last_error.?);
    }
    for ([_][]const u8{ "Content-Type", "ACCEPT", "Mcp-Session-Id", "MCP-Protocol-Version" }) |name| {
        try std.testing.expectError(error.CommandFailed, addOptions(&ctx, &.{ "--header", try std.fmt.allocPrint(ctx.allocator, "{s}: value", .{name}) }));
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(ctx.allocator, "pylond sets the {s} header for the MCP transport.", .{name}), ctx.last_error.?);
    }
}

test "MCP server names and HTTP URL validation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    for ([_][]const u8{ "a", "012_-", "__proto__", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) |name| try std.testing.expectEqualStrings(name, try serverName(&ctx, name));
    for ([_][]const u8{ "", "A", "name.dot", "two words", "../a", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) |name| {
        try std.testing.expectError(error.CommandFailed, serverName(&ctx, name));
        try std.testing.expectEqualStrings("MCP server names must match [a-z0-9_-]{1,32}.", ctx.last_error.?);
    }
    for ([_][]const u8{ "https://test", "HTTP://localhost:0/a b?q=x#y", "http://[::1]:65535/mcp", "http://test:", "http://@test", "http://:@test", "https:///test/path", "http://127.1", "http://0x7f000001", "http://test/path@user:pass", "https://例子.test" }) |url| {
        const add = try addOptions(&ctx, &.{ "--url", url });
        try std.testing.expectEqualStrings(url, core.text(add.config, "url"));
    }
    for ([_][]const u8{ "file:///tmp/a", "https://", "https://?q=x", "http://user@test", "http://:pass@test", "http://a%20b", "http://a b", "http://test:65536", "http://test:-1", "http://test:1_0", "http://a\xc2\xa0b.test", "http://a%E3%80%80b.test", "http://[bad]", "http://[::1]x", "http://[fe80::1%eth0]", "http://999.1", "http://1.2.3.4.5", "http://test.123", "http://%zz", "http://0xFFFFFFFFFFFFFFFFF" }) |url| {
        try std.testing.expectError(error.CommandFailed, addOptions(&ctx, &.{ "--url", url }));
        try std.testing.expectEqualStrings(url_error, ctx.last_error.?);
    }
}

test "MCP display redacts literal credentials without changing stored values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    const raw = "{\"type\":\"http\",\"url\":\"https://test\",\"headers\":{\"literal\":\"secret\",\"reference\":\"${KEY}\",\"bearer\":\"Bearer ${TOKEN}\",\"bad\":\"bearer ${TOKEN}\",\"n\":42,\"nil\":null},\"env\":{\"TOKEN\":\"literal\",\"REF\":\"${_X2}\",\"suffix\":\"${X}\\n\"},\"other\":true}";
    const entry = (try std.json.parseFromSlice(Value, ctx.allocator, raw, .{})).value;
    const displayed = try displayEntry(&ctx, entry);
    try std.testing.expectEqualStrings(raw, try store.json(&ctx, entry, false));
    const headers = core.field(displayed, "headers");
    for ([_][]const u8{ "literal", "bad", "n", "nil" }) |key| try std.testing.expectEqualStrings("[redacted]", core.text(headers, key));
    try std.testing.expectEqualStrings("${KEY}", core.text(headers, "reference"));
    try std.testing.expectEqualStrings("Bearer ${TOKEN}", core.text(headers, "bearer"));
    try std.testing.expectEqualStrings("[redacted]", core.text(core.field(displayed, "env"), "suffix"));
    try std.testing.expectEqualStrings("${_X2}", core.text(core.field(displayed, "env"), "REF"));
    for ([_][]const u8{ "null", "42", "[]", "\"value\"", "{\"headers\":null,\"env\":[]}" }) |text| {
        const value = (try std.json.parseFromSlice(Value, ctx.allocator, text, .{})).value;
        try std.testing.expectEqualStrings(text, try store.json(&ctx, try displayEntry(&ctx, value), false));
    }
    const Case = struct { raw: []const u8, kind: []const u8 };
    for ([_]Case{
        .{ .raw = "null", .kind = "invalid" },
        .{ .raw = "[]", .kind = "invalid" },
        .{ .raw = "{}", .kind = "stdio" },
        .{ .raw = "{\"type\":\"http\",\"command\":\"node\"}", .kind = "http" },
        .{ .raw = "{\"type\":\"streamable_http\"}", .kind = "http" },
        .{ .raw = "{\"url\":null}", .kind = "http" },
        .{ .raw = "{\"url\":\"x\",\"command\":null}", .kind = "stdio" },
    }) |case| try std.testing.expectEqualStrings(case.kind, transport((try std.json.parseFromSlice(Value, ctx.allocator, case.raw, .{})).value));
}

test "MCP management adds replaces gets lists and removes without losing settings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    ctx.paths.home = try tmp.dir.realPathFileAlloc(ctx.io, ".", ctx.allocator);
    try std.testing.expectEqualStrings("No user-configured MCP servers.", try run(&ctx, &.{"list"}));
    try tmp.dir.writeFile(ctx.io, .{ .sub_path = "config.json", .data = "{\"model\":\"mine\",\"mcpServers\":{\"z\":null}}" });
    const added = try run(&ctx, &.{ "add", "__proto__", "--env", "KEY=SOURCE", "--", "node", "--help", "" });
    try std.testing.expect(std.mem.startsWith(u8, added, "Added user MCP server \"__proto__\".\n"));
    try std.testing.expect(std.mem.endsWith(u8, added, reload_hint));
    try std.testing.expectEqualStrings("__proto__: stdio\nz: invalid", try run(&ctx, &.{"list"}));
    try std.testing.expectError(error.CommandFailed, run(&ctx, &.{ "add", "__proto__", "--", "false" }));
    try std.testing.expectEqualStrings("User MCP server \"__proto__\" already exists. Use --force to replace it.", ctx.last_error.?);
    const replaced = try run(&ctx, &.{ "add", "__proto__", "--force", "--url", "https://test", "--header", "X-Key: secret" });
    try std.testing.expect(std.mem.startsWith(u8, replaced, "Replaced user MCP server"));
    const details = try run(&ctx, &.{ "get", "__proto__" });
    try std.testing.expect(std.mem.find(u8, details, "secret") == null);
    try std.testing.expect(std.mem.find(u8, details, "[redacted]") != null);
    const config = try store.readObject(&ctx, try store.join(&ctx, &.{ ctx.paths.home, "config.json" }));
    const entry = core.field(core.field(config, "mcpServers"), "__proto__");
    try std.testing.expect(!entry.object.contains("env") and !entry.object.contains("command"));
    try std.testing.expectEqualStrings("secret", core.text(core.field(entry, "headers"), "x-key"));
    try std.testing.expectEqualStrings("mine", core.text(config, "model"));
    try std.testing.expect(std.mem.startsWith(u8, try run(&ctx, &.{ "remove", "__proto__" }), "Removed user MCP server"));
    for ([_][]const u8{ "get", "remove" }) |action| {
        try std.testing.expectError(error.CommandFailed, run(&ctx, &.{ action, "__proto__" }));
        try std.testing.expectEqualStrings("User MCP server \"__proto__\" was not found.", ctx.last_error.?);
    }
    _ = try run(&ctx, &.{ "remove", "z" });
    try std.testing.expectEqualStrings("No user-configured MCP servers.", try run(&ctx, &.{"list"}));
    const final = try store.readObject(&ctx, try store.join(&ctx, &.{ ctx.paths.home, "config.json" }));
    try std.testing.expectEqualStrings("{\"model\":\"mine\",\"mcpServers\":{}}", try store.json(&ctx, final, false));
}

test "MCP dispatch and malformed config fail without writes or a lingering lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = testContext(arena.allocator());
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    ctx.paths.home = try tmp.dir.realPathFileAlloc(ctx.io, ".", ctx.allocator);
    for ([_][]const []const u8{ &.{}, &.{"wat"}, &.{ "list", "extra" }, &.{"get"}, &.{ "remove", "name", "extra" } }) |args| {
        try std.testing.expectError(error.CommandFailed, run(&ctx, args));
        try std.testing.expectEqualStrings(help, ctx.last_error.?);
    }
    try std.testing.expectError(error.CommandFailed, run(&ctx, &.{"add"}));
    for ([_][]const u8{ "{", "null", "{\"mcpServers\":null}", "{\"mcpServers\":[]}", "{\"mcpServers\":42}" }) |raw| {
        try tmp.dir.writeFile(ctx.io, .{ .sub_path = "config.json", .data = raw });
        try std.testing.expectError(error.CommandFailed, run(&ctx, &.{ "add", "new", "--", "node" }));
        try std.testing.expectEqualStrings(raw, try tmp.dir.readFileAlloc(ctx.io, "config.json", ctx.allocator, .unlimited));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(ctx.io, ".manage-lock", .{}));
    }
    try tmp.dir.writeFile(ctx.io, .{ .sub_path = "config.json", .data = "{}" });
    const held = try store.lock(&ctx, ctx.paths.home);
    defer held.deinit();
    try std.testing.expectEqualStrings("No user-configured MCP servers.", try run(&ctx, &.{"list"}));
    try std.testing.expectError(error.CommandFailed, run(&ctx, &.{ "add", "new", "--", "node" }));
    try std.testing.expect(std.mem.startsWith(u8, ctx.last_error.?, "Management lock exists"));
    try std.testing.expectEqualStrings("{}", try tmp.dir.readFileAlloc(ctx.io, "config.json", ctx.allocator, .unlimited));
}
