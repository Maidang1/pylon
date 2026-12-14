//! The MCP credential editor owns its input until explicitly submitted or
//! cancelled. Neither the composer nor incoming questions see these bytes.
const std = @import("std");
const j = @import("state_json.zig");
const eq = @import("../../../core/values.zig").eq;
const Key = @import("../keybindings.zig").Key;
const Modal = @import("../view.zig").Modal;
const Allocator = std.mem.Allocator;
const S = []const u8;
const text = j.text;
const State = @import("state.zig").State;
const login = @import("mcp_login.zig");

pub fn endpoint(url: S) S {
    const base = url[0 .. std.mem.indexOfAny(u8, url, "?#") orelse url.len];
    const uri = std.Uri.parse(base) catch return "(invalid endpoint)";
    return if (uri.user != null or uri.password != null) "(credentials in URL)" else base;
}

fn userHttp(row: j.Value) bool {
    return eq(text(row, "source"), "user") and eq(text(row, "transport"), "http") and
        j.flag(row, "trusted") and !j.flag(row, "trust_pending") and text(row, "name").len != 0;
}

fn installBlock(row: j.Value) ?S {
    if (!j.flag(row, "enabled")) return "Enable this server before connecting.";
    const url = text(row, "url");
    if (std.mem.indexOf(u8, url, "${") != null) return "Credentials require a fixed endpoint.";
    @import("../../../core/http_endpoint.zig").validate(endpoint(url)) catch
        return "Credentials require HTTPS or loopback HTTP without URL credentials.";
    return null;
}

pub fn enterPastes(row: j.Value) bool {
    return userHttp(row) and eq(text(row, "status"), "failed") and installBlock(row) == null;
}

pub fn hint(row: j.Value) S {
    if (eq(text(row, "source"), "project")) return "c discover · t tools · e enable · r reconnect · a/x trust/reject · Esc";
    if (!userHttp(row)) return "c discover · t tools · e enable · r reconnect · Esc close";
    if (installBlock(row) != null) return "c discover · d remove credential · t tools · e enable · r reconnect · Esc";
    if (eq(text(row, "status"), "failed")) return "l OAuth · c discover · Enter/p paste token · d remove · t tools · e enable · r reconnect · Esc";
    return "l OAuth · c discover · p paste token · d remove · t tools · e enable · r reconnect · Esc";
}

const Phase = enum { idle, token, confirm, login_confirm, logging_in, installing, removing, interrupted, unknown };

pub const Control = struct {
    phase: Phase = .idle,
    server: S = "",
    url: S = "",
    message: S = "",
    secret: std.ArrayList(u8) = .empty,
    catalog: @import("mcp_catalog.zig").Catalog = .{},
    job: ?login.Job = null,
    login_scroll: usize = 0,

    pub fn captures(self: *const Control) bool {
        return self.catalog.active or switch (self.phase) {
            .token, .confirm, .login_confirm, .logging_in, .interrupted, .unknown => true,
            else => false,
        };
    }

    fn wipe(self: *Control, a: Allocator) void {
        std.crypto.secureZero(u8, self.secret.items);
        self.secret.deinit(a);
        self.secret = .empty;
    }

    pub fn reset(self: *Control, a: Allocator) void {
        if (self.job) |*job| job.deinit(a);
        self.catalog.reset(a);
        self.wipe(a);
        self.* = .{};
    }

    // A socket loss or reattachment can occur halfway through typing. Swallow
    // the remaining input until Esc, even if an approval is waiting.
    pub fn interrupt(self: *Control, a: Allocator) void {
        const next: Phase = switch (self.phase) {
            .idle => .idle,
            .installing, .removing, .unknown => .unknown,
            .token, .confirm, .login_confirm, .logging_in, .interrupted => .interrupted,
        };
        self.reset(a);
        self.phase = next;
    }

    pub fn begin(self: *Control, s: *State, row: j.Value, remove: bool) !void {
        if (self.phase != .idle) return;
        if (s.connection != .connected or !s.session_attached) {
            self.message = "Connect to a local session first.";
            return;
        }
        if (!userHttp(row)) {
            self.message = "Credentials require a trusted user HTTP server.";
            return;
        }
        if (!remove) if (installBlock(row)) |reason| {
            self.message = reason;
            return;
        };
        // mcp.state replaces the entire roster, including all of its strings.
        self.server = try s.str(text(row, "name"));
        self.url = try s.str(text(row, "url"));
        self.message = "";
        self.phase = if (remove) .confirm else .token;
    }

    pub fn modal(self: *Control, a: Allocator) !Modal {
        if (self.phase == .login_confirm) return .{
            .tone = .amber,
            .title = try a.print("Start OAuth login for {s}?", .{self.server}),
            .details = try a.print("{s}\nContact this server and its authorization provider.\nCompleting consent replaces the saved local grant.", .{endpoint(self.url)}),
            .hint = "y start login · n or Esc cancel",
        };
        if (self.job) |job| return .{
            .title = try a.print("OAuth login · {s}", .{self.server}),
            .placement = if (job.link != null) .main_pane else .centered,
            .scroll = &self.login_scroll,
            .details = if (job.link) |url| try a.print("Open this URL in your browser to authorize Pylon.\n{s}\n{s}", .{ url, self.message }) else "Discovering OAuth metadata…",
            .hint = if (job.link != null) "c copy login URL · PgUp/PgDn scroll · Esc cancel login" else "Esc cancel login",
        };
        if (self.phase == .interrupted or self.phase == .unknown) return .{
            .title = if (self.phase == .unknown) "MCP credential status unknown" else "MCP credential entry cancelled",
            .details = if (self.phase == .unknown) "The connection changed before the reply. Check the server before retrying." else "The connection or target changed. Review the server before trying again.",
            .hint = "Esc back",
        };
        if (self.phase == .confirm) return .{
            .tone = .amber,
            .title = try a.print("Remove local credential for {s}?", .{self.server}),
            .details = try a.print("{s}\nDeletes the saved token or OAuth grant for this name across workspaces.\nKeeps the server registration.", .{endpoint(self.url)}),
            .hint = "y remove · n or Esc cancel",
        };
        return .{
            .title = try a.print("Paste token for {s}", .{self.server}),
            .search_label = "Bearer token  ",
            .search_placeholder = "Type or paste a token",
            .search = if (self.secret.items.len == 0) "" else "••••••••",
            .details = try a.print("{s}\nReplaces any local token or OAuth grant and connects to this endpoint.\n{s}", .{ endpoint(self.url), self.message }),
            .hint = "Enter save and verify · Ctrl+U clear · Esc cancel",
        };
    }

    pub fn paste(self: *Control, a: Allocator, bytes: S) !void {
        if (self.catalog.active) return self.catalog.paste(a, bytes);
        if (self.phase != .token) return;
        try self.append(a, std.mem.trim(u8, bytes, &std.ascii.whitespace));
    }

    fn append(self: *Control, a: Allocator, token: S) !void {
        for (token) |c| if (c < 33 or c >= 127) {
            self.wipe(a);
            self.message = "Use one token without spaces or line breaks.";
            return;
        };
        try self.secret.appendSlice(a, token);
        self.message = "";
    }

    fn current(self: *const Control, s: *State) bool {
        if (s.connection != .connected or !s.session_attached) return false;
        for (s.panels.rows(.mcp)) |row| {
            if (eq(text(row, "name"), self.server) and eq(text(row, "url"), self.url) and userHttp(row))
                return self.phase == .confirm or installBlock(row) == null;
        }
        return false;
    }

    pub fn key(self: *Control, s: *State, k: Key) !void {
        // Physical keys only. A printable character bound to a global action
        // must never submit, exit or open another editor while typing.
        if ((k.ctrl and k.is("c")) or (k.plain() and k.is("escape"))) {
            const running = self.job != null;
            self.reset(s.allocator);
            if (running) self.message = "OAuth login cancelled.";
            return;
        }
        if (self.phase == .interrupted or self.phase == .unknown) return;
        if (self.phase == .token and k.ctrl and k.is("u")) {
            self.message = "";
            return self.wipe(s.allocator);
        }
        if (!k.plain()) return;
        if (self.phase == .login_confirm) {
            if (k.is("n")) return self.reset(s.allocator);
            if (!k.is("y")) return;
            if (!self.current(s)) return self.interrupt(s.allocator);
            self.job = login.Job.start(s, self.server, self.url) catch |err| {
                self.phase = .idle;
                self.message = switch (err) {
                    error.ConfiguredAuthorization => "OAuth unavailable. Authorization is already configured.",
                    error.RegistrationChanged => "User registration changed or missing. Use /reload before login.",
                    else => "Cannot start login. Check the local configuration and pylon-agent installation.",
                };
                return;
            };
            self.phase = .logging_in;
            self.login_scroll = 0;
            return;
        }
        if (self.job) |job| {
            if (k.is("pageup")) self.login_scroll -|= 3;
            if (k.is("pagedown")) self.login_scroll +|= 3;
            if (k.is("c")) {
                const url = job.link orelse return;
                s.clipboard = try s.str(url);
                self.message = "Waiting for the browser callback…";
            }
            return;
        }
        if (self.phase == .confirm) {
            if (k.is("n")) return self.reset(s.allocator);
            if (!k.is("y")) return;
            if (!self.current(s)) return self.interrupt(s.allocator);
            try s.request("mcp.remove_connection", .{ .server = self.server });
            self.phase = .removing;
            self.message = "Removing local credential…";
            return;
        }
        if (self.phase != .token) return;
        if (k.is("backspace")) {
            if (self.secret.items.len > 0) {
                std.crypto.secureZero(u8, self.secret.items[self.secret.items.len - 1 ..]);
                _ = self.secret.pop();
            }
            self.message = "";
        } else if (k.is("enter") or k.is("return") or k.is("kpenter")) {
            if (self.secret.items.len == 0) {
                self.message = "The pasted token is empty.";
                return;
            }
            if (!self.current(s)) return self.interrupt(s.allocator);
            defer self.wipe(s.allocator);
            try s.request("mcp.set_static_token", .{ .server = self.server, .token = @as(S, self.secret.items) });
            self.phase = .installing;
            self.message = "Saving and verifying token…";
        } else if (k.text.len != 0 and k.text[0] >= ' ') try self.append(s.allocator, k.text);
    }

    pub fn poll(self: *Control, s: *State) !bool {
        const job = &(self.job orelse return false);
        if (!self.current(s)) {
            self.interrupt(s.allocator);
            return true;
        }
        const had_link = job.link != null;
        const success = try job.poll(s.allocator) orelse return had_link != (job.link != null);
        defer {
            job.deinit(s.allocator);
            self.job = null;
            self.phase = .idle;
        }
        if (!success or job.link == null) {
            self.message = job.failure();
            return true;
        }
        login.check(s, self.server, self.url) catch {
            self.message = "Registration changed during login. Check the local grant and use /reload.";
            return true;
        };
        self.message = try s.a().print("Authorized {s}. Reconnect requested.", .{self.server});
        try s.request("mcp.reconnect", .{ .server = self.server });
        try s.request("mcp.list", .{});
        return true;
    }

    pub fn receive(self: *Control, s: *State, event: S, payload: j.Value) !bool {
        const install = self.phase == .installing;
        if (!install and self.phase != .removing) return false;
        const result: S = if (install) "mcp.token_result" else "mcp.removed";
        const prefix: S = if (install) "mcp.set_static_token failed: " else "mcp.remove_connection failed: ";
        const msg = text(payload, "message");
        const unsupported = eq(msg, if (install) "Unknown command: mcp.set_static_token" else "Unknown command: mcp.remove_connection");
        if (eq(event, "error") and unsupported) {
            self.message = "Restart pylond with a version that supports MCP credentials.";
        } else if (eq(event, "error") and std.mem.startsWith(u8, msg, prefix)) {
            const reason = msg[prefix.len..];
            const detail: S = for ([_]struct { S, S }{
                .{ "ConfiguredAuthorization", "Authorization is already configured." },
                .{ "ServerDisabled", "Server disabled." },
                .{ "ServerUntrusted", "Server untrusted." },
                .{ "InvalidBearerToken", "Invalid bearer token." },
                .{ "InvalidMcpEndpoint", "Invalid endpoint." },
                .{ "DynamicMcpEndpoint", "Tokens require a fixed endpoint." },
                .{ "AccessDenied", "Local credential store access denied." },
            }) |pair| {
                if (eq(reason, pair[0])) break pair[1];
            } else "Check the server and local credential store.";
            self.message = try s.a().print("Credential operation failed for {s}. {s}", .{ self.server, detail });
        } else if (eq(event, result) and eq(text(payload, "server"), self.server)) {
            if (!install) {
                self.message = try s.a().print("{s} {s}.", .{ if (j.flag(payload, "removed")) "Removed local credential for" else "No saved credential for", self.server });
            } else if (j.flag(payload, "verified")) {
                const count = j.get(payload, "toolCount");
                self.message = if (count == .integer)
                    try s.a().print("Connected {s} · {d} tool{s}", .{ self.server, count.integer, if (count.integer == 1) "" else "s" })
                else
                    try s.a().print("Connected {s}", .{self.server});
            } else {
                const reason = text(payload, "error");
                const category: S = for ([_]S{ "http-unauthorized", "http-error", "verification-timeout", "network-unreachable", "server-rejected-handshake" }) |known| {
                    if (eq(reason, known)) break known;
                } else "unverified";
                self.message = if (eq(reason, "credential-changed"))
                    try s.a().print("Credential changed for {s}. Check the connection.", .{self.server})
                else
                    try s.a().print("Token saved for {s} · verification pending ({s})", .{ self.server, category });
            }
        } else return false;
        self.phase = .idle;
        try s.request("mcp.list", .{});
        return true;
    }
};

const testing = std.testing;
const Panels = @import("../panel_ui.zig").Panels;
const fixture =
    \\{"type":"mcp.state","payload":{"servers":[{"name":"docs","source":"user","transport":"http","trusted":true,"enabled":true,"status":"failed","url":"https://docs.example/mcp?private=query"}]}}
;

fn setup(s: *State) !void {
    s.connection = .connected;
    s.session_attached = true;
    s.panel = .mcp;
    _ = try s.applyLine(fixture);
}

test "MCP credentials own input through questions, remain masked, and only enter the native request" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    var p = Panels.init(testing.allocator);
    defer p.deinit();
    try setup(&s);
    try p.key(&s, .{ .name = "enter" }, s.a());
    try p.paste(&s, "one\ntwo");
    try testing.expectEqual(0, s.mcp_ui.secret.items.len);
    try p.key(&s, .{ .name = "enter" }, s.a());
    try testing.expectEqual(0, s.outbound.items.len);
    _ = try s.applyLine(
        \\{"type":"question.request","payload":{"call_id":"q","question":"reply?"}}
    );
    try testing.expect(s.panels.question() != null);
    try p.paste(&s, "  fixture-only/ \n");
    try p.key(&s, .{ .name = "a", .text = "A" }, s.a());
    try p.key(&s, .{ .name = "backspace" }, s.a());
    try p.key(&s, .{ .name = "b", .text = "B" }, s.a());
    const modal_view = try s.mcp_ui.modal(s.a());
    try testing.expectEqualStrings("••••••••", modal_view.search.?);
    try testing.expect(std.mem.indexOf(u8, modal_view.details, "private") == null);
    try testing.expect(std.mem.indexOf(u8, modal_view.details, "fixture-only") == null);
    try testing.expectEqual(0, p.draft.items.len);
    try testing.expectEqual(0, s.outbound.items.len);
    try p.key(&s, .{ .name = "enter" }, s.a());
    try testing.expectEqualStrings("{\"type\":\"mcp.set_static_token\",\"payload\":{\"server\":\"docs\",\"token\":\"fixture-only/B\"}}\n", s.outbound.items);
    try testing.expectEqual(0, s.mcp_ui.secret.items.len);
    try testing.expect(s.panels.question() != null);
    const sent = s.outbound.items;
    s.clearOutbound();
    try testing.expect(std.mem.allEqual(u8, sent, 0));
    _ = try s.applyLine(
        \\{"type":"mcp.token_result","payload":{"server":"other","verified":true}}
    );
    try testing.expectEqual(.installing, s.mcp_ui.phase);
    _ = try s.applyLine(
        \\{"type":"mcp.token_result","payload":{"server":"docs","verified":false,"error":"fixture-only/B"}}
    );
    try testing.expectEqualStrings("Token saved for docs · verification pending (unverified)", s.mcp_ui.message);
    try testing.expectEqualStrings("{\"type\":\"mcp.list\",\"payload\":{}}\n", s.outbound.items);
    try testing.expectEqual(0, s.entries.items.len);
}

test "MCP credentials reject project, ACP and stdio, and recheck the target before saving or deleting" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try setup(&s);
    const c = &s.mcp_ui;
    for ([_]S{ "project", "acp", "user" }) |source| {
        const row = try std.json.parseFromSliceLeaky(j.Value, s.a(), try std.json.Stringify.valueAlloc(s.a(), .{
            .name = "docs",
            .source = source,
            .transport = if (eq(source, "user")) @as(S, "stdio") else "http",
            .url = "https://docs.example",
            .trusted = true,
            .enabled = true,
        }, .{}), .{});
        try c.begin(&s, row, false);
        try c.begin(&s, row, true);
        try testing.expect(!c.captures());
    }
    for ([_]bool{ false, true }) |remove| {
        _ = try s.applyLine(fixture);
        try c.begin(&s, s.panels.rows(.mcp)[0], remove);
        try c.paste(s.allocator, "fixture");
        _ = try s.applyLine(
            \\{"type":"mcp.state","payload":{"servers":[{"name":"docs","source":"user","transport":"http","trusted":true,"enabled":true,"url":"https://docs.example/mcp?private=changed"}]}}
        );
        try c.key(&s, .{ .name = if (remove) "y" else "enter" });
        try testing.expectEqual(.interrupted, c.phase);
        try testing.expectEqual(0, c.secret.items.len);
        try c.key(&s, .{ .name = "escape" });
    }
    try testing.expectEqual(0, s.outbound.items.len);
}

test "MCP credentials drop input on disconnect and redact command errors" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try setup(&s);
    const c = &s.mcp_ui;
    try c.begin(&s, s.panels.rows(.mcp)[0], false);
    try c.paste(s.allocator, "unused");
    s.disconnected();
    try c.paste(s.allocator, "more");
    try testing.expectEqual(.interrupted, c.phase);
    try testing.expectEqual(0, c.secret.items.len);
    try c.key(&s, .{ .name = "escape" });
    try setup(&s);
    try c.begin(&s, s.panels.rows(.mcp)[0], false);
    try c.paste(s.allocator, "fixture-secret");
    try c.key(&s, .{ .name = "enter" });
    s.clearOutbound();
    _ = try s.applyLine(
        \\{"type":"error","payload":{"message":"mcp.set_static_token failed: fixture-secret"}}
    );
    try testing.expectEqual(.idle, c.phase);
    try testing.expect(std.mem.indexOf(u8, c.message, "fixture-secret") == null);
    try testing.expectEqual(0, s.entries.items.len);
}

test "MCP token entry requires an enabled trusted user server with a fixed secure endpoint" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try setup(&s);
    const row = s.panels.rows(.mcp)[0];
    for ([_]S{ "http://remote.example/mcp", "https://user:password@docs.example/mcp", "https://docs.example/${WORKSPACE}" }) |url| {
        row.object.getPtr("url").?.string = url;
        try s.mcp_ui.begin(&s, row, false);
        try testing.expect(!s.mcp_ui.captures());
    }
    row.object.getPtr("url").?.string = "http://127.0.0.1:9876/mcp";
    row.object.getPtr("enabled").?.bool = false;
    try s.mcp_ui.begin(&s, row, false);
    try testing.expect(!s.mcp_ui.captures());
    try s.mcp_ui.begin(&s, row, true);
    try testing.expectEqual(.confirm, s.mcp_ui.phase);
    try s.mcp_ui.key(&s, .{ .name = "n" });
    row.object.getPtr("enabled").?.bool = true;
    row.object.getPtr("trusted").?.bool = false;
    try s.mcp_ui.begin(&s, row, false);
    try s.mcp_ui.begin(&s, row, true);
    try testing.expect(!s.mcp_ui.captures());
    try testing.expectEqual(0, s.outbound.items.len);
}

test "MCP credential removal pins its server across reorder and never replays after a lost reply" {
    var s = State.init(testing.allocator);
    defer s.deinit();
    try setup(&s);
    const c = &s.mcp_ui;
    try c.begin(&s, s.panels.rows(.mcp)[0], true);
    _ = try s.applyLine(
        \\{"type":"mcp.state","payload":{"servers":[{"name":"other"},{"name":"docs","source":"user","transport":"http","trusted":true,"enabled":true,"url":"https://docs.example/mcp?private=query"}]}}
    );
    try c.key(&s, .{ .name = "enter" });
    try c.paste(s.allocator, "y");
    try testing.expectEqual(0, s.outbound.items.len);
    try c.key(&s, .{ .name = "y" });
    try testing.expectEqualStrings("{\"type\":\"mcp.remove_connection\",\"payload\":{\"server\":\"docs\"}}\n", s.outbound.items);
    s.disconnected();
    _ = try s.applyLine(
        \\{"type":"session.attached","payload":{"session_id":"next"}}
    );
    try testing.expectEqual(.unknown, c.phase);
    try c.key(&s, .{ .name = "y" });
    try testing.expectEqual(0, s.outbound.items.len);
}
