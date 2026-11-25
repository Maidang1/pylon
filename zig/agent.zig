const std = @import("std");
const ResponsesClient = @import("responses.zig");

const Allocator = std.mem.Allocator;

pub const DeltaCallbackC = *const fn (
    chunk_ptr: [*]const u8,
    chunk_len: usize,
    user_data: ?*anyopaque,
) callconv(.c) void;

// ============================================================================
// C ABI 导出门面（委托给全局 Agent 实例）
// ============================================================================

/// 返回库版本号
export fn agent_version() callconv(.c) [*:0]const u8 {
    return "zig-agent-ffi 1.0";
}

/// 运行时更新 Responses API 配置（仅更新非空字段）；返回 0 表示成功
export fn agent_configure(
    base_url_ptr: ?[*]const u8,
    base_url_len: usize,
    api_key_ptr: ?[*]const u8,
    api_key_len: usize,
    model_ptr: ?[*]const u8,
    model_len: usize,
    instructions_ptr: ?[*]const u8,
    instructions_len: usize,
) callconv(.c) c_int {
    const agent = Agent.shared();
    agent.lock();
    defer agent.unlock();

    const ok = agent.configure(
        sliceFromC(base_url_ptr, base_url_len),
        sliceFromC(api_key_ptr, api_key_len),
        sliceFromC(model_ptr, model_len),
        sliceFromC(instructions_ptr, instructions_len),
    );
    return if (ok) 0 else -1;
}

/// 重置多轮对话上下文（清除 previous_response_id 与缓存）
export fn agent_reset() callconv(.c) void {
    const agent = Agent.shared();
    agent.lock();
    defer agent.unlock();

    agent.reset();
}

/// 读取最近一次错误信息（snprintf 语义：缓冲不足时返回所需字节数）
export fn agent_last_error(out_ptr: [*]u8, out_cap: usize) callconv(.c) usize {
    const agent = Agent.shared();
    agent.lock();
    defer agent.unlock();

    return agent.readLastError(out_ptr[0..out_cap]);
}

/// 同步发送消息到 Responses API，返回完整回复（snprintf 语义）
export fn agent_send(
    msg_ptr: [*]const u8,
    msg_len: usize,
    out_ptr: [*]u8,
    out_cap: usize,
) callconv(.c) usize {
    if (msg_len == 0) return 0;

    const agent = Agent.shared();
    agent.lock();
    defer agent.unlock();

    return agent.send(msg_ptr[0..msg_len], out_ptr[0..out_cap]);
}

/// 以 SSE 流式方式发送消息，收到每个 delta 即触发回调，最终返回完整回复
export fn agent_send_stream(
    msg_ptr: [*]const u8,
    msg_len: usize,
    on_delta_cb: ?DeltaCallbackC,
    user_data: ?*anyopaque,
    out_ptr: [*]u8,
    out_cap: usize,
) callconv(.c) usize {
    if (msg_len == 0) return 0;

    const agent = Agent.shared();
    agent.lock();
    defer agent.unlock();

    return agent.sendStream(msg_ptr[0..msg_len], out_ptr[0..out_cap], on_delta_cb, user_data);
}

// ============================================================================
// 面向对象核心类：Agent / OwnedConfig / ReplyCache / StreamBridge
// ============================================================================

const Agent = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    http_client: std.http.Client,
    mutex: std.Io.Mutex = .init,

    config: OwnedConfig,
    cache: ReplyCache,
    last_response_id: ?[]u8 = null,
    last_error: ?[]u8 = null,

    var singleton: Agent = undefined;
    var init_state: std.atomic.Value(u8) = .init(0); // 0=未初始化, 1=初始化中, 2=就绪

    fn shared() *Agent {
        if (init_state.load(.acquire) == 2) return &singleton;

        if (init_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            const alloc = std.heap.smp_allocator;
            singleton = .{
                .allocator = alloc,
                .threaded = .init(alloc, .{ .environ = .empty }),
                .http_client = undefined,
                .config = OwnedConfig.fromEnv(alloc),
                .cache = .{ .allocator = alloc },
            };
            singleton.http_client = .{
                .allocator = alloc,
                .io = singleton.threaded.io(),
            };
            init_state.store(2, .release);
            return &singleton;
        }

        while (init_state.load(.acquire) != 2) {
            std.atomic.spinLoopHint();
        }
        return &singleton;
    }

    fn lock(self: *Agent) void {
        self.mutex.lockUncancelable(self.threaded.io());
    }

    fn unlock(self: *Agent) void {
        self.mutex.unlock(self.threaded.io());
    }

    fn configure(
        self: *Agent,
        base_url: ?[]const u8,
        api_key: ?[]const u8,
        model: ?[]const u8,
        instructions: ?[]const u8,
    ) bool {
        return self.config.update(base_url, api_key, model, instructions);
    }

    fn reset(self: *Agent) void {
        self.replaceOptional(&self.last_response_id, null);
        self.replaceOptional(&self.last_error, null);
        self.cache.clear();
    }

    fn readLastError(self: *const Agent, out: []u8) usize {
        const err_text = self.last_error orelse return 0;
        return copyToOutBuffer(out, err_text);
    }

    fn send(self: *Agent, msg: []const u8, out: []u8) usize {
        return self.execute(msg, out, null, null);
    }

    fn sendStream(
        self: *Agent,
        msg: []const u8,
        out: []u8,
        stream_cb: ?DeltaCallbackC,
        user_data: ?*anyopaque,
    ) usize {
        return self.execute(msg, out, stream_cb, user_data);
    }

    fn execute(
        self: *Agent,
        msg: []const u8,
        out: []u8,
        stream_cb: ?DeltaCallbackC,
        user_data: ?*anyopaque,
    ) usize {
        if (self.cache.takeIfMatches(msg, out)) |written| {
            return written;
        }

        var client = ResponsesClient.init(self.allocator, &self.http_client, self.config.view());
        defer client.deinit();

        const req_opts: ResponsesClient.RequestOptions = .{
            .input = msg,
            .previous_response_id = self.last_response_id,
        };

        const result = if (stream_cb) |cb| blk: {
            var bridge: StreamBridge = .{ .cb = cb, .user_data = user_data };
            break :blk client.stream(req_opts, StreamBridge.onDelta, &bridge);
        } else client.create(req_opts);

        var res = result catch |err| {
            const detail = client.lastError() orelse @errorName(err);
            self.replaceOptional(&self.last_error, detail);

            const formatted = std.fmt.allocPrint(self.allocator, "error: {s}", .{detail}) catch return 0;
            defer self.allocator.free(formatted);
            return self.writeOrCache(msg, formatted, out);
        };
        defer res.deinit(self.allocator);

        if (res.response_id) |new_id| {
            self.replaceOptional(&self.last_response_id, new_id);
        }
        self.replaceOptional(&self.last_error, null);
        return self.writeOrCache(msg, res.text, out);
    }

    fn writeOrCache(self: *Agent, msg: []const u8, reply: []const u8, out: []u8) usize {
        if (out.len < reply.len) {
            self.cache.store(msg, reply);
            return reply.len;
        }
        @memcpy(out[0..reply.len], reply);
        return reply.len;
    }

    fn replaceOptional(self: *Agent, slot: *?[]u8, value: ?[]const u8) void {
        if (slot.*) |old| {
            self.allocator.free(old);
            slot.* = null;
        }
        if (value) |text| {
            slot.* = self.allocator.dupe(u8, text) catch null;
        }
    }
};

const OwnedConfig = struct {
    allocator: Allocator,
    base_url: ?[]u8 = null,
    api_key: ?[]u8 = null,
    model: ?[]u8 = null,
    instructions: ?[]u8 = null,

    fn fromEnv(allocator: Allocator) OwnedConfig {
        return .{
            .allocator = allocator,
            .base_url = dupEnv(allocator, "OPENAI_BASE_URL"),
            .api_key = dupEnv(allocator, "OPENAI_API_KEY"),
            .model = dupEnv(allocator, "OPENAI_MODEL"),
            .instructions = dupEnv(allocator, "OPENAI_INSTRUCTIONS"),
        };
    }

    fn update(
        self: *OwnedConfig,
        base_url: ?[]const u8,
        api_key: ?[]const u8,
        model: ?[]const u8,
        instructions: ?[]const u8,
    ) bool {
        return self.setSlot(&self.base_url, base_url) and
            self.setSlot(&self.api_key, api_key) and
            self.setSlot(&self.model, model) and
            self.setSlot(&self.instructions, instructions);
    }

    fn setSlot(self: *OwnedConfig, slot: *?[]u8, value: ?[]const u8) bool {
        const text = value orelse return true;
        const copy = self.allocator.dupe(u8, text) catch return false;
        if (slot.*) |old| self.allocator.free(old);
        slot.* = copy;
        return true;
    }

    fn view(self: *const OwnedConfig) ResponsesClient.Config {
        return .{
            .base_url = self.base_url orelse "https://api.openai.com/v1",
            .api_key = self.api_key orelse "",
            .model = self.model orelse "gpt-4.1-mini",
            .instructions = self.instructions,
        };
    }
};

/// 缓存因 out_cap 不足未能一次写入的回复，防止调用方扩容重试时重复发请求
const ReplyCache = struct {
    allocator: Allocator,
    input: ?[]u8 = null,
    output: ?[]u8 = null,

    fn clear(self: *ReplyCache) void {
        if (self.input) |p| self.allocator.free(p);
        if (self.output) |p| self.allocator.free(p);
        self.input = null;
        self.output = null;
    }

    fn store(self: *ReplyCache, input: []const u8, output: []const u8) void {
        self.clear();
        self.input = self.allocator.dupe(u8, input) catch null;
        self.output = self.allocator.dupe(u8, output) catch null;
    }

    fn takeIfMatches(self: *ReplyCache, input: []const u8, out: []u8) ?usize {
        const cached_in = self.input orelse return null;
        const cached_out = self.output orelse return null;

        if (!std.mem.eql(u8, cached_in, input)) {
            self.clear();
            return null;
        }

        const needed = copyToOutBuffer(out, cached_out);
        if (out.len >= needed) self.clear();
        return needed;
    }
};

const StreamBridge = struct {
    cb: DeltaCallbackC,
    user_data: ?*anyopaque,

    fn onDelta(delta: []const u8, raw_ctx: ?*anyopaque) void {
        const bridge: *const StreamBridge = @ptrCast(@alignCast(raw_ctx.?));
        bridge.cb(delta.ptr, delta.len, bridge.user_data);
    }
};

fn sliceFromC(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    if (ptr == null or len == 0) return null;
    return ptr.?[0..len];
}

fn dupEnv(allocator: Allocator, name: [*:0]const u8) ?[]u8 {
    const raw = std.c.getenv(name) orelse return null;
    const slice = std.mem.span(raw);
    if (slice.len == 0) return null;
    return allocator.dupe(u8, slice) catch null;
}

fn copyToOutBuffer(out: []u8, text: []const u8) usize {
    if (out.len < text.len) return text.len;
    @memcpy(out[0..text.len], text);
    return text.len;
}

test {
    _ = ResponsesClient;
}
