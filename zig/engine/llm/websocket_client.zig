//! A private HTTP(S) connection upgraded to an RFC 6455 client. No extensions.
const std = @import("std");
const Cancel = @import("responses.zig").Cancel;
const S = []const u8;
const A = std.mem.Allocator;
const Client = std.http.Client;

pub const Socket = struct {
    client: Client,
    conn: *Client.Connection,

    pub fn open(a: A, io: std.Io, uri: std.Uri, bearer: S, account: S, session: ?S, cancel: *Cancel) !*Socket {
        const self = try a.create(Socket);
        errdefer a.destroy(self);
        self.* = .{ .client = .{ .allocator = a, .io = io }, .conn = undefined };
        errdefer self.client.deinit();

        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        var key_buf: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &nonce);
        const id = session orelse &std.fmt.bytesToHex(nonce, .lower);
        if (id.len == 0) return error.InvalidSessionId;
        for (id) |c| if (c < 33 or c > 126) return error.InvalidSessionId;
        const headers = [_]std.http.Header{
            .{ .name = "Upgrade", .value = "websocket" },
            .{ .name = "Sec-WebSocket-Version", .value = "13" },
            .{ .name = "Sec-WebSocket-Key", .value = key },
            .{ .name = "OpenAI-Beta", .value = "responses_websockets=2026-02-06" },
            .{ .name = "chatgpt-account-id", .value = account },
            .{ .name = "originator", .value = "pylon" },
            .{ .name = "session_id", .value = id },
            .{ .name = "x-client-request-id", .value = id },
        };
        var req = try self.client.request(.GET, uri, .{
            .headers = .{
                .connection = .{ .override = "Upgrade" },
                .authorization = .{ .override = bearer },
                .user_agent = .{ .override = "pylon" },
                .accept_encoding = .omit,
            },
            .extra_headers = &headers,
            .redirect_behavior = .unhandled,
        });
        self.conn = req.connection.?;
        // Detach only after a successful upgrade. Never drain a rejected
        // handshake as an HTTP body or recycle the upgraded stream.
        defer {
            self.conn.closing = true;
            req.deinit();
        }
        cancel.bind(self.fd());
        defer cancel.unbind();
        try req.sendBodiless();
        const response = try req.receiveHead(&.{});
        if (@backingInt(response.head.status) != 101) return error.UpgradeRejected;
        var sha = std.crypto.hash.Sha1.init(.{});
        sha.update(key);
        sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        var digest: [20]u8 = undefined;
        sha.final(&digest);
        var buf: [28]u8 = undefined;
        const expected = std.base64.standard.Encoder.encode(&buf, &digest);
        var accept = false;
        var upgrade = false;
        var connection = false;
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-accept")) accept = std.mem.eql(u8, h.value, expected);
            if (std.ascii.eqlIgnoreCase(h.name, "upgrade")) upgrade = std.ascii.eqlIgnoreCase(h.value, "websocket");
            if (std.ascii.eqlIgnoreCase(h.name, "sec-websocket-extensions")) return error.InvalidUpgrade;
            if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
                var tokens = std.mem.tokenizeAny(u8, h.value, " ,\t");
                while (tokens.next()) |token| {
                    if (std.ascii.eqlIgnoreCase(token, "upgrade")) connection = true;
                }
            }
        }
        if (!accept or !upgrade or !connection) return error.InvalidUpgrade;
        req.connection = null;
        return self;
    }

    pub fn destroy(self: *Socket) void {
        const a = self.client.allocator;
        self.client.connection_pool.release(self.conn, self.client.io);
        self.client.deinit();
        a.destroy(self);
    }

    pub fn fd(self: *Socket) std.posix.fd_t {
        return self.conn.stream_reader.stream.socket.handle;
    }

    /// Takes a disposable payload and masks it in place with a new key.
    pub fn send(self: *Socket, opcode: u8, payload: []u8) !void {
        var mask: [4]u8 = undefined;
        self.client.io.random(&mask);
        const w = self.conn.writer();
        try w.writeByte(0x80 | opcode);
        if (payload.len < 126) {
            try w.writeByte(0x80 | @as(u8, @intCast(payload.len)));
        } else if (payload.len <= 65535) {
            try w.writeByte(0xfe);
            try w.writeInt(u16, @intCast(payload.len), .big);
        } else {
            try w.writeByte(0xff);
            try w.writeInt(u64, payload.len, .big);
        }
        try w.writeAll(&mask);
        for (payload, 0..) |*byte, i| byte.* ^= mask[i % 4];
        try w.writeAll(payload);
        try self.conn.flush();
    }

    /// Reassemble one message, including control frames between fragments.
    pub fn receive(self: *Socket, a: A) ![]u8 {
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(a);
        const r = self.conn.reader();
        var fragmented = false;
        while (true) {
            const first = try r.takeByte();
            const second = try r.takeByte();
            if (first & 0x70 != 0 or second & 0x80 != 0) return error.InvalidFrame;
            const fin = first & 0x80 != 0;
            const opcode = first & 15;
            const len: u64 = switch (second) {
                126 => try r.takeInt(u16, .big),
                127 => try r.takeInt(u64, .big),
                else => second,
            };
            if (opcode >= 8) {
                if (!fin or len > 125) return error.InvalidFrame;
                var buf: [125]u8 = undefined;
                const data = buf[0..@intCast(len)];
                try r.readSliceAll(data);
                switch (opcode) {
                    8 => {
                        self.send(8, data) catch {};
                        return error.EndOfStream;
                    },
                    9 => try self.send(10, data),
                    10 => {},
                    else => return error.InvalidFrame,
                }
                continue;
            }
            if (if (fragmented) opcode != 0 else opcode != 1 and opcode != 2) return error.InvalidFrame;
            if (len > 32 * 1024 * 1024 - bytes.items.len) return error.FrameTooLarge;
            try r.readSliceAll(try bytes.addManyAsSlice(a, @intCast(len)));
            if (fin) return bytes.toOwnedSlice(a);
            fragmented = true;
        }
    }
};
