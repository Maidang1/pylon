const std = @import("std");
const frames = @import("../protocol/frames.zig");
const policy = @import("../policy/policy.zig");

const Allocator = std.mem.Allocator;

pub const MAX_SKILL_BYTES = 256 * 1024;
pub const MAX_DESC_BYTES = 1024;
pub const MAX_INDEX_DESC_CHARS = 250;
pub const MAX_INDEX_BYTES = 8 * 1024;

pub const Source = enum {
    user,
    claude_user,
    project,
    claude_project,

    pub fn toString(self: Source) []const u8 {
        return @tagName(self);
    }

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .user => "user (~/.pylon/skills)",
            .claude_user => "claude_user (~/.claude/skills)",
            .project => "project (.pylon/skills)",
            .claude_project => "claude_project (.claude/skills)",
        };
    }
};

pub const Visibility = enum {
    auto,
    manual,
    model,
    off,

    pub fn toString(self: Visibility) []const u8 {
        return @tagName(self);
    }

    pub fn fromString(s: []const u8) ?Visibility {
        return std.meta.stringToEnum(Visibility, s);
    }

    pub fn modelVisible(self: Visibility) bool {
        return self == .auto or self == .model;
    }

    pub fn userVisible(self: Visibility) bool {
        return self == .auto or self == .manual;
    }
};

pub const VisibilityOrigin = enum {
    default,
    frontmatter,
    user,
    project,
    session,

    pub fn toString(self: VisibilityOrigin) []const u8 {
        return @tagName(self);
    }
};

pub const ContextMode = enum {
    @"inline",
    fork,

    pub fn toString(self: ContextMode) []const u8 {
        return @tagName(self);
    }
};

pub const VisibilityRule = struct {
    pattern: []u8,
    value: Visibility,

    pub fn deinit(self: *VisibilityRule, a: Allocator) void {
        a.free(self.pattern);
        self.* = undefined;
    }
};

pub const SkillRecord = struct {
    name: []u8,
    source: Source,
    dir: []u8,
    path: []u8,
    description: []u8,
    argument_hint: ?[]u8 = null,
    context: ContextMode = .@"inline",
    body: []u8,
    visibility: Visibility = .auto,
    visibility_origin: VisibilityOrigin = .default,
    valid: bool = true,
    error_msg: ?[]u8 = null,
    shadowed_by: ?Source = null,
    ignored_fields: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *SkillRecord, a: Allocator) void {
        a.free(self.name);
        a.free(self.dir);
        a.free(self.path);
        a.free(self.description);
        if (self.argument_hint) |h| a.free(h);
        a.free(self.body);
        if (self.error_msg) |e| a.free(e);
        for (self.ignored_fields.items) |f| a.free(f);
        self.ignored_fields.deinit(a);
        self.* = undefined;
    }
};

pub const DiscoveryResult = struct {
    skills: std.ArrayList(SkillRecord) = .empty,
    diagnostics: std.ArrayList([]u8) = .empty,
    index_truncated: bool = false,

    pub fn deinit(self: *DiscoveryResult, a: Allocator) void {
        for (self.skills.items) |*sk| sk.deinit(a);
        self.skills.deinit(a);
        for (self.diagnostics.items) |d| a.free(d);
        self.diagnostics.deinit(a);
        self.* = undefined;
    }

    pub fn modelVisibleCount(self: *const DiscoveryResult) usize {
        var n: usize = 0;
        for (self.skills.items) |sk| {
            if (sk.valid and sk.shadowed_by == null and sk.visibility.modelVisible()) n += 1;
        }
        return n;
    }

    pub fn findActive(self: *const DiscoveryResult, name: []const u8) ?*const SkillRecord {
        for (self.skills.items) |*sk| {
            if (sk.shadowed_by == null and std.mem.eql(u8, sk.name, name)) return sk;
        }
        return null;
    }
};

pub fn isValidSkillName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (!((c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-')) return false;
    }
    return true;
}

// --------------------------------------------------------- frontmatter parser

pub const ParseOptions = struct {
    require_frontmatter: bool = false,
};

pub const ParsedSkill = struct {
    name: []u8,
    description: []u8,
    argument_hint: ?[]u8 = null,
    context: ContextMode = .@"inline",
    body: []u8,
    fm_visibility: Visibility = .auto,
    has_fm_visibility: bool = false,
    ignored_fields: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *ParsedSkill, a: Allocator) void {
        a.free(self.name);
        a.free(self.description);
        if (self.argument_hint) |h| a.free(h);
        a.free(self.body);
        for (self.ignored_fields.items) |f| a.free(f);
        self.ignored_fields.deinit(a);
        self.* = undefined;
    }
};

pub const ParseResult = union(enum) {
    ok: ParsedSkill,
    err: []u8,

    pub fn deinit(self: *ParseResult, a: Allocator) void {
        switch (self.*) {
            .ok => |*p| p.deinit(a),
            .err => |m| a.free(m),
        }
        self.* = undefined;
    }
};

fn parseErr(a: Allocator, comptime fmt: []const u8, args: anytype) ParseResult {
    const msg = std.fmt.allocPrint(a, fmt, args) catch return .{ .err = &.{} };
    return .{ .err = msg };
}

fn stripUtf8Bom(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) return s[3..];
    return s;
}

fn hasFrontmatterHeader(s: []const u8) bool {
    if (std.mem.startsWith(u8, s, "---\n")) return true;
    if (std.mem.startsWith(u8, s, "---\r\n")) return true;
    return false;
}

fn isLineHorizontalRule(line: []const u8) bool {
    const tr = std.mem.trimEnd(u8, line, " \t\r");
    return std.mem.eql(u8, tr, "---");
}

fn isBlockScalarIndicator(val: []const u8) bool {
    if (val.len == 0) return false;
    if (val[0] != '|' and val[0] != '>') return false;
    if (val.len == 1) return true;
    return val[1] == '-' or val[1] == '+' or val[1] == ' ' or val[1] == '\t' or std.ascii.isDigit(val[1]);
}

fn parseQuotedString(a: Allocator, raw: []const u8, quote: u8) ![]u8 {
    if (raw.len < 2 or raw[0] != quote) return error.InvalidYamlValue;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var i: usize = 1;
    var closed = false;
    while (i < raw.len) {
        const c = raw[i];
        if (quote == '"') {
            if (c == '\\') {
                if (i + 1 >= raw.len) return error.InvalidYamlValue;
                i += 1;
                switch (raw[i]) {
                    '"' => try out.writer.writeByte('"'),
                    '\\' => try out.writer.writeByte('\\'),
                    'n' => try out.writer.writeByte('\n'),
                    'r' => try out.writer.writeByte('\r'),
                    't' => try out.writer.writeByte('\t'),
                    else => |esc| try out.writer.writeByte(esc),
                }
                i += 1;
                continue;
            }
            if (c == '"') {
                closed = true;
                i += 1;
                break;
            }
        } else {
            if (c == '\'') {
                if (i + 1 < raw.len and raw[i + 1] == '\'') {
                    try out.writer.writeByte('\'');
                    i += 2;
                    continue;
                }
                closed = true;
                i += 1;
                break;
            }
        }
        try out.writer.writeByte(c);
        i += 1;
    }
    if (!closed) return error.InvalidYamlValue;
    const tail = std.mem.trim(u8, raw[i..], " \t");
    if (tail.len > 0 and tail[0] != '#') return error.InvalidYamlValue;
    return out.toOwnedSlice();
}

fn validateFlowList(raw: []const u8) bool {
    const tr = std.mem.trim(u8, raw, " \t");
    if (tr.len < 2 or tr[0] != '[' or tr[tr.len - 1] != ']') return false;
    var in_single = false;
    var in_double = false;
    var escaped = false;
    for (tr[1 .. tr.len - 1]) |c| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_double) {
            if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_double = false;
            }
            continue;
        }
        if (in_single) {
            if (c == '\'') in_single = false;
            continue;
        }
        if (c == '"') {
            in_double = true;
        } else if (c == '\'') {
            in_single = true;
        } else if (c == '[' or c == ']' or c == '{' or c == '}') {
            return false;
        }
    }
    return !in_single and !in_double and !escaped;
}

fn parseScalarString(a: Allocator, raw: []const u8) ![]u8 {
    const tr = std.mem.trim(u8, raw, " \t");
    if (tr.len == 0) return a.dupe(u8, "");
    if (tr[0] == '"' or tr[0] == '\'') return parseQuotedString(a, tr, tr[0]);
    if (tr[0] == '[' or tr[0] == '{') return error.InvalidYamlValue;
    return a.dupe(u8, tr);
}

fn parseYamlBool(raw: []const u8) ?bool {
    const tr = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(tr, "true")) return true;
    if (std.ascii.eqlIgnoreCase(tr, "false")) return false;
    return null;
}

fn extractFallbackDescription(a: Allocator, body: []const u8, fallback_name: []const u8) ![]u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    var para: std.Io.Writer.Allocating = .init(a);
    defer para.deinit();

    while (lines.next()) |raw_line| {
        const tr = std.mem.trim(u8, raw_line, " \r\t");
        if (tr.len == 0) {
            if (para.written().len > 0) break;
            continue;
        }
        if (tr[0] == '#') {
            if (para.written().len > 0) break;
            const heading = std.mem.trim(u8, tr, "# \t");
            if (heading.len > 0) {
                try para.writer.writeAll(heading);
                break;
            }
            continue;
        }
        if (para.written().len > 0) try para.writer.writeByte(' ');
        try para.writer.writeAll(tr);
        if (para.written().len >= MAX_DESC_BYTES) break;
    }
    if (para.written().len == 0) return a.dupe(u8, fallback_name);
    const slice = utf8Prefix(para.written(), MAX_DESC_BYTES);
    return a.dupe(u8, slice);
}

pub fn parseSkillDocument(a: Allocator, dir_name: []const u8, raw_content: []const u8, opts: ParseOptions) ParseResult {
    const content = stripUtf8Bom(raw_content);
    if (!hasFrontmatterHeader(content)) {
        if (opts.require_frontmatter) {
            return parseErr(a, "Missing YAML frontmatter (must start with '---')", .{});
        }
        if (!isValidSkillName(dir_name)) {
            return parseErr(a, "Invalid skill name '{s}' (must match [a-z0-9-]{{1,64}})", .{dir_name});
        }
        const desc = extractFallbackDescription(a, content, dir_name) catch return parseErr(a, "OutOfMemory", .{});
        var legacy_ok = false;
        defer if (!legacy_ok) a.free(desc);
        const body = a.dupe(u8, content) catch return parseErr(a, "OutOfMemory", .{});
        defer if (!legacy_ok) a.free(body);
        const name = a.dupe(u8, dir_name) catch return parseErr(a, "OutOfMemory", .{});
        legacy_ok = true;
        return .{ .ok = .{
            .name = name,
            .description = desc,
            .body = body,
        } };
    }

    // Skip opening `---\n` or `---\r\n`
    const first_nl = std.mem.indexOfScalar(u8, content, '\n') orelse return parseErr(a, "Line 1: unclosed YAML frontmatter", .{});
    var pos: usize = first_nl + 1;
    var line_no: usize = 2;

    var fm_lines: std.ArrayList(struct { no: usize, text: []const u8 }) = .empty;
    defer fm_lines.deinit(a);

    var body_start: ?usize = null;
    while (pos <= content.len) {
        const next_nl = std.mem.indexOfScalarPos(u8, content, pos, '\n');
        const line_end = next_nl orelse content.len;
        const line = std.mem.trimEnd(u8, content[pos..line_end], "\r");
        if (isLineHorizontalRule(line)) {
            body_start = if (next_nl) |nl| nl + 1 else content.len;
            break;
        }
        fm_lines.append(a, .{ .no = line_no, .text = line }) catch return parseErr(a, "OutOfMemory", .{});
        if (next_nl == null) break;
        pos = next_nl.? + 1;
        line_no += 1;
    }

    const bs = body_start orelse return parseErr(a, "Line 1: unclosed YAML frontmatter", .{});

    var fm_name: ?[]u8 = null;
    var fm_desc: ?[]u8 = null;
    var arg_hint: ?[]u8 = null;
    var disable_model: bool = false;
    var user_invocable: bool = true;
    var has_vis_flag: bool = false;
    var ctx_mode: ContextMode = .@"inline";
    var ignored: std.ArrayList([]u8) = .empty;
    var transferred = false;
    defer if (!transferred) {
        if (fm_name) |n| a.free(n);
        if (fm_desc) |d| a.free(d);
        if (arg_hint) |h| a.free(h);
        for (ignored.items) |it| a.free(it);
        ignored.deinit(a);
    };

    for (fm_lines.items, 0..) |entry, idx| {
        const line = entry.text;
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        if (line[0] == ' ' or line[0] == '\t') {
            return parseErr(a, "Line {d}: nested YAML structure is not supported", .{entry.no});
        }
        if (line[0] == '-') {
            return parseErr(a, "Line {d}: top-level YAML list is not supported", .{entry.no});
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
            return parseErr(a, "Line {d}: expected 'key: value'", .{entry.no});
        };
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (key.len == 0) return parseErr(a, "Line {d}: empty key", .{entry.no});

        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (isBlockScalarIndicator(val)) {
            return parseErr(a, "Line {d}: YAML block scalar ('|' or '>') is not supported", .{entry.no});
        }
        if (val.len == 0) {
            // Check if the next non-empty non-comment line is indented or a YAML list item.
            var j = idx + 1;
            while (j < fm_lines.items.len) : (j += 1) {
                const nxt = fm_lines.items[j].text;
                const ntr = std.mem.trim(u8, nxt, " \t");
                if (ntr.len == 0 or ntr[0] == '#') continue;
                if (nxt[0] == ' ' or nxt[0] == '\t' or nxt[0] == '-') {
                    return parseErr(a, "Line {d}: nested YAML structure for '{s}' is not supported", .{ fm_lines.items[j].no, key });
                }
                break;
            }
        }

        if (std.mem.eql(u8, key, "name")) {
            const v = parseScalarString(a, val) catch return parseErr(a, "Line {d}: invalid string for 'name'", .{entry.no});
            if (!isValidSkillName(v)) {
                a.free(v);
                return parseErr(a, "Line {d}: invalid skill name (must match [a-z0-9-]{{1,64}})", .{entry.no});
            }
            if (fm_name) |old| a.free(old);
            fm_name = v;
        } else if (std.mem.eql(u8, key, "description")) {
            const v = parseScalarString(a, val) catch return parseErr(a, "Line {d}: invalid string for 'description'", .{entry.no});
            if (v.len > MAX_DESC_BYTES) {
                a.free(v);
                return parseErr(a, "Line {d}: description exceeds {d} bytes", .{ entry.no, MAX_DESC_BYTES });
            }
            if (fm_desc) |old| a.free(old);
            fm_desc = v;
        } else if (std.mem.eql(u8, key, "argument-hint")) {
            const v = parseScalarString(a, val) catch return parseErr(a, "Line {d}: invalid string for 'argument-hint'", .{entry.no});
            if (arg_hint) |old| a.free(old);
            arg_hint = v;
        } else if (std.mem.eql(u8, key, "disable-model-invocation")) {
            disable_model = parseYamlBool(val) orelse return parseErr(a, "Line {d}: 'disable-model-invocation' must be true or false", .{entry.no});
            has_vis_flag = true;
        } else if (std.mem.eql(u8, key, "user-invocable")) {
            user_invocable = parseYamlBool(val) orelse return parseErr(a, "Line {d}: 'user-invocable' must be true or false", .{entry.no});
            has_vis_flag = true;
        } else if (std.mem.eql(u8, key, "context")) {
            const v = parseScalarString(a, val) catch return parseErr(a, "Line {d}: invalid string for 'context'", .{entry.no});
            defer a.free(v);
            if (std.mem.eql(u8, v, "inline")) {
                ctx_mode = .@"inline";
            } else if (std.mem.eql(u8, v, "fork")) {
                ctx_mode = .fork;
            } else {
                return parseErr(a, "Line {d}: 'context' must be 'inline' or 'fork'", .{entry.no});
            }
        } else if (std.mem.eql(u8, key, "allowed-tools") or
            std.mem.eql(u8, key, "hooks") or
            std.mem.eql(u8, key, "model") or
            std.mem.eql(u8, key, "agent"))
        {
            if (val.len > 0 and val[0] == '[') {
                if (!validateFlowList(val)) return parseErr(a, "Line {d}: invalid flow list for '{s}'", .{ entry.no, key });
            } else if (val.len > 0) {
                const tmp = parseScalarString(a, val) catch return parseErr(a, "Line {d}: unsupported value for '{s}'", .{ entry.no, key });
                a.free(tmp);
            }
            const already = for (ignored.items) |it| {
                if (std.mem.eql(u8, it, key)) break true;
            } else false;
            if (!already) {
                const dup = a.dupe(u8, key) catch return parseErr(a, "OutOfMemory", .{});
                ignored.append(a, dup) catch {
                    a.free(dup);
                    return parseErr(a, "OutOfMemory", .{});
                };
            }
        } else {
            // Unknown flat field: still validate subset syntax (scalar or flow list)
            if (val.len > 0 and val[0] == '[') {
                if (!validateFlowList(val)) return parseErr(a, "Line {d}: invalid flow list for '{s}'", .{ entry.no, key });
            } else if (val.len > 0) {
                const tmp = parseScalarString(a, val) catch return parseErr(a, "Line {d}: unsupported YAML value for '{s}'", .{ entry.no, key });
                a.free(tmp);
            }
        }
    }

    const eff_name = fm_name orelse blk: {
        if (!isValidSkillName(dir_name)) {
            return parseErr(a, "Invalid skill name '{s}' (must match [a-z0-9-]{{1,64}})", .{dir_name});
        }
        break :blk a.dupe(u8, dir_name) catch return parseErr(a, "OutOfMemory", .{});
    };
    defer if (!transferred and fm_name == null) a.free(eff_name);
    if (opts.require_frontmatter) {
        if (fm_name == null) return parseErr(a, "Frontmatter missing required 'name'", .{});
        if (fm_desc == null or std.mem.trim(u8, fm_desc.?, " \t").len == 0) {
            return parseErr(a, "Frontmatter missing required 'description'", .{});
        }
    }

    var body_slice = content[bs..];
    if (std.mem.startsWith(u8, body_slice, "\r\n")) body_slice = body_slice[2..] else if (std.mem.startsWith(u8, body_slice, "\n")) body_slice = body_slice[1..];
    const body = a.dupe(u8, body_slice) catch return parseErr(a, "OutOfMemory", .{});
    defer if (!transferred) a.free(body);

    const eff_desc = fm_desc orelse (extractFallbackDescription(a, body, eff_name) catch return parseErr(a, "OutOfMemory", .{}));

    const fm_vis: Visibility = if (!disable_model and user_invocable)
        .auto
    else if (disable_model and user_invocable)
        .manual
    else if (!disable_model and !user_invocable)
        .model
    else
        .off;

    transferred = true;
    return .{ .ok = .{
        .name = eff_name,
        .description = eff_desc,
        .argument_hint = arg_hint,
        .context = ctx_mode,
        .body = body,
        .fm_visibility = fm_vis,
        .has_fm_visibility = has_vis_flag,
        .ignored_fields = ignored,
    } };
}

// --------------------------------------------------------- config & visibility

const LayerConfig = struct {
    claude_compat: ?bool = null,
    rules: std.ArrayList(VisibilityRule) = .empty,

    fn deinit(self: *LayerConfig, a: Allocator) void {
        for (self.rules.items) |*r| r.deinit(a);
        self.rules.deinit(a);
        self.* = undefined;
    }
};

fn loadSkillConfigLayer(a: Allocator, io: std.Io, path: []const u8, diagnostics: *std.ArrayList([]u8)) LayerConfig {
    var layer: LayerConfig = .{};
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return layer,
        else => {
            const msg = std.fmt.allocPrint(a, "Failed to read config {s}: {s}", .{ path, @errorName(err) }) catch return layer;
            diagnostics.append(a, msg) catch a.free(msg);
            return layer;
        },
    };
    defer a.free(raw);

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
        const msg = std.fmt.allocPrint(a, "Invalid JSON in {s}; skills settings from this file were ignored.", .{path}) catch return layer;
        diagnostics.append(a, msg) catch a.free(msg);
        return layer;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        const msg = std.fmt.allocPrint(a, "Config {s} root must be a JSON object; skills settings ignored.", .{path}) catch return layer;
        diagnostics.append(a, msg) catch a.free(msg);
        return layer;
    }
    const skills_val = parsed.value.object.get("skills") orelse return layer;
    if (skills_val != .object) {
        const msg = std.fmt.allocPrint(a, "Invalid 'skills' section in {s} (expected object); layer ignored.", .{path}) catch return layer;
        diagnostics.append(a, msg) catch a.free(msg);
        return layer;
    }
    const skills_obj = skills_val.object;
    var compat_opt: ?bool = null;
    if (skills_obj.get("claude_compat")) |cv| {
        if (cv != .bool) {
            const msg = std.fmt.allocPrint(a, "Invalid 'skills.claude_compat' in {s} (expected boolean); layer ignored.", .{path}) catch return layer;
            diagnostics.append(a, msg) catch a.free(msg);
            return layer;
        }
        compat_opt = cv.bool;
    }
    if (skills_obj.get("visibility")) |vv| {
        if (vv != .object) {
            const msg = std.fmt.allocPrint(a, "Invalid 'skills.visibility' in {s} (expected object); layer ignored.", .{path}) catch return layer;
            diagnostics.append(a, msg) catch a.free(msg);
            return layer;
        }
        var it = vv.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .string) {
                layer.deinit(a);
                const msg = std.fmt.allocPrint(a, "Invalid visibility value for '{s}' in {s} (expected string); layer ignored.", .{ entry.key_ptr.*, path }) catch return .{};
                diagnostics.append(a, msg) catch a.free(msg);
                return .{};
            }
            const vis = Visibility.fromString(entry.value_ptr.string) orelse {
                layer.deinit(a);
                const msg = std.fmt.allocPrint(a, "Unknown visibility '{s}' for '{s}' in {s} (expected auto|manual|model|off); layer ignored.", .{ entry.value_ptr.string, entry.key_ptr.*, path }) catch return .{};
                diagnostics.append(a, msg) catch a.free(msg);
                return .{};
            };
            const pat = a.dupe(u8, entry.key_ptr.*) catch continue;
            layer.rules.append(a, .{ .pattern = pat, .value = vis }) catch {
                a.free(pat);
                layer.deinit(a);
                return .{};
            };
        }
    }
    layer.claude_compat = compat_opt;
    return layer;
}

/// Exact name beats prefix match (`foo-*` or `*`); longer prefix beats shorter prefix.
pub fn matchLayer(rules: []const VisibilityRule, name: []const u8) ?Visibility {
    for (rules) |r| {
        if (std.mem.eql(u8, r.pattern, name)) return r.value;
    }
    var best_len: usize = 0;
    var best_vis: ?Visibility = null;
    for (rules) |r| {
        if (r.pattern.len == 0 or r.pattern[r.pattern.len - 1] != '*') continue;
        const prefix = r.pattern[0 .. r.pattern.len - 1];
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        if (best_vis == null or prefix.len > best_len) {
            best_len = prefix.len;
            best_vis = r.value;
        }
    }
    return best_vis;
}

pub fn resolveVisibility(
    name: []const u8,
    fm_vis: Visibility,
    has_fm: bool,
    user_rules: []const VisibilityRule,
    project_rules: []const VisibilityRule,
    session_rules: []const VisibilityRule,
) struct { value: Visibility, origin: VisibilityOrigin } {
    var value: Visibility = fm_vis;
    var origin: VisibilityOrigin = if (has_fm) .frontmatter else .default;
    if (matchLayer(user_rules, name)) |v| {
        value = v;
        origin = .user;
    }
    if (matchLayer(project_rules, name)) |v| {
        value = v;
        origin = .project;
    }
    if (matchLayer(session_rules, name)) |v| {
        value = v;
        origin = .session;
    }
    return .{ .value = value, .origin = origin };
}

// ----------------------------------------------------------------- discovery

pub fn discover(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
    session_rules: []const VisibilityRule,
) !DiscoveryResult {
    var res: DiscoveryResult = .{};
    errdefer res.deinit(a);

    const user_cfg_path = try std.fmt.allocPrint(a, "{s}/config.json", .{home_dir});
    defer a.free(user_cfg_path);
    var user_layer = loadSkillConfigLayer(a, io, user_cfg_path, &res.diagnostics);
    defer user_layer.deinit(a);

    const proj_cfg_path = try std.fmt.allocPrint(a, "{s}/.pylon/settings.json", .{workspace});
    defer a.free(proj_cfg_path);
    var proj_layer = loadSkillConfigLayer(a, io, proj_cfg_path, &res.diagnostics);
    defer proj_layer.deinit(a);

    const claude_compat = proj_layer.claude_compat orelse user_layer.claude_compat orelse true;

    const ScanRoot = struct {
        source: Source,
        root_path: []const u8,
        rel_prefix: ?[]const u8,
    };

    var roots_buf: [4]ScanRoot = undefined;
    var root_count: usize = 0;

    const user_root = try std.fmt.allocPrint(a, "{s}/skills", .{home_dir});
    defer a.free(user_root);
    roots_buf[root_count] = .{ .source = .user, .root_path = user_root, .rel_prefix = null };
    root_count += 1;

    var claude_user_root: ?[]u8 = null;
    defer if (claude_user_root) |p| a.free(p);
    if (claude_compat and claude_home != null) {
        claude_user_root = try std.fmt.allocPrint(a, "{s}/skills", .{claude_home.?});
        roots_buf[root_count] = .{ .source = .claude_user, .root_path = claude_user_root.?, .rel_prefix = null };
        root_count += 1;
    }

    const proj_root = try std.fmt.allocPrint(a, "{s}/.pylon/skills", .{workspace});
    defer a.free(proj_root);
    roots_buf[root_count] = .{ .source = .project, .root_path = proj_root, .rel_prefix = ".pylon/skills" };
    root_count += 1;

    var claude_proj_root: ?[]u8 = null;
    defer if (claude_proj_root) |p| a.free(p);
    if (claude_compat) {
        claude_proj_root = try std.fmt.allocPrint(a, "{s}/.claude/skills", .{workspace});
        roots_buf[root_count] = .{ .source = .claude_project, .root_path = claude_proj_root.?, .rel_prefix = ".claude/skills" };
        root_count += 1;
    }

    var winners: std.StringHashMapUnmanaged(Source) = .empty;
    defer winners.deinit(a);

    for (roots_buf[0..root_count]) |scan| {
        var dir = std.Io.Dir.cwd().openDir(io, scan.root_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory and entry.kind != .sym_link) continue;
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            if (std.mem.indexOfScalar(u8, entry.name, '/') != null) continue;

            if (scan.rel_prefix) |rel_prefix| {
                const rel_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ rel_prefix, entry.name });
                defer a.free(rel_dir);
                var rp_dir = policy.resolvePath(a, io, workspace, rel_dir) catch continue;
                const inside_dir = rp_dir.inside;
                rp_dir.deinit(a);
                if (!inside_dir) continue;

                const rel_file = try std.fmt.allocPrint(a, "{s}/{s}/SKILL.md", .{ rel_prefix, entry.name });
                defer a.free(rel_file);
                var rp_file = policy.resolvePath(a, io, workspace, rel_file) catch continue;
                const inside_file = rp_file.inside;
                rp_file.deinit(a);
                if (!inside_file) continue;
            }

            const skill_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ scan.root_path, entry.name });
            errdefer a.free(skill_dir);
            const skill_path = try std.fmt.allocPrint(a, "{s}/SKILL.md", .{skill_dir});
            errdefer a.free(skill_path);

            const content = std.Io.Dir.cwd().readFileAlloc(io, skill_path, a, .limited(MAX_SKILL_BYTES)) catch |err| {
                if (err == error.FileNotFound or err == error.IsDir) {
                    a.free(skill_dir);
                    a.free(skill_path);
                    continue;
                }
                const err_msg = if (err == error.StreamTooLong)
                    try std.fmt.allocPrint(a, "SKILL.md exceeds {d}KB limit", .{MAX_SKILL_BYTES / 1024})
                else
                    try std.fmt.allocPrint(a, "Failed to read SKILL.md: {s}", .{@errorName(err)});
                try res.skills.append(a, .{
                    .name = try a.dupe(u8, entry.name),
                    .source = scan.source,
                    .dir = skill_dir,
                    .path = skill_path,
                    .description = try a.dupe(u8, ""),
                    .body = try a.dupe(u8, ""),
                    .valid = false,
                    .error_msg = err_msg,
                });
                continue;
            };
            defer a.free(content);

            var parsed = parseSkillDocument(a, entry.name, content, .{});
            switch (parsed) {
                .err => |err_msg| {
                    try res.skills.append(a, .{
                        .name = try a.dupe(u8, entry.name),
                        .source = scan.source,
                        .dir = skill_dir,
                        .path = skill_path,
                        .description = try a.dupe(u8, ""),
                        .body = try a.dupe(u8, ""),
                        .valid = false,
                        .error_msg = err_msg,
                    });
                },
                .ok => |*ok| {
                    // Ownership of ok fields transfers to rec (or freed via parsed.deinit if only on error).
                    const vis = resolveVisibility(
                        ok.name,
                        ok.fm_visibility,
                        ok.has_fm_visibility,
                        user_layer.rules.items,
                        proj_layer.rules.items,
                        session_rules,
                    );
                    var shadowed: ?Source = null;
                    if (winners.get(ok.name)) |winner| {
                        shadowed = winner;
                    } else {
                        try winners.put(a, ok.name, scan.source);
                    }
                    const rec = SkillRecord{
                        .name = ok.name,
                        .source = scan.source,
                        .dir = skill_dir,
                        .path = skill_path,
                        .description = ok.description,
                        .argument_hint = ok.argument_hint,
                        .context = ok.context,
                        .body = ok.body,
                        .visibility = vis.value,
                        .visibility_origin = vis.origin,
                        .valid = true,
                        .shadowed_by = shadowed,
                        .ignored_fields = ok.ignored_fields,
                    };
                    // Zero out transferred fields on ok so we don't double-free.
                    ok.* = undefined;
                    try res.skills.append(a, rec);
                },
            }
        }
    }

    std.mem.sort(SkillRecord, res.skills.items, {}, struct {
        fn lt(_: void, x: SkillRecord, y: SkillRecord) bool {
            const cmp = std.mem.order(u8, x.name, y.name);
            if (cmp != .eq) return cmp == .lt;
            // Active (unshadowed) before shadowed, then by source priority.
            if ((x.shadowed_by == null) != (y.shadowed_by == null)) return x.shadowed_by == null;
            return @intFromEnum(x.source) < @intFromEnum(y.source);
        }
    }.lt);

    return res;
}

pub fn isInsideDiscoveredSkillDir(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    home_dir: []const u8,
    claude_home: ?[]const u8,
    real_path: []const u8,
) bool {
    var disc = discover(a, io, workspace, home_dir, claude_home, &.{}) catch return false;
    defer disc.deinit(a);
    for (disc.skills.items) |sk| {
        if (!sk.valid or sk.shadowed_by != null) continue;
        const real_dir = std.Io.Dir.realPathFileAbsoluteAlloc(io, sk.dir, a) catch continue;
        defer a.free(real_dir);
        if (isWithinPath(real_dir, real_path)) return true;
    }
    return false;
}

fn isWithinPath(root: []const u8, path: []const u8) bool {
    const r = std.mem.trimEnd(u8, root, "/");
    if (!std.mem.startsWith(u8, path, r)) return false;
    return path.len == r.len or path[r.len] == '/';
}

// ----------------------------------------------------------------- rendering

fn splitShellArgs(a: Allocator, args: []const u8) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |it| a.free(it);
        out.deinit(a);
    }
    var buf: std.Io.Writer.Allocating = .init(a);
    defer buf.deinit();

    var in_token = false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const c = args[i];
        if (quote != 0) {
            if (quote == '"' and c == '\\' and i + 1 < args.len) {
                i += 1;
                try buf.writer.writeByte(args[i]);
            } else if (c == quote) {
                quote = 0;
            } else {
                try buf.writer.writeByte(c);
            }
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            in_token = true;
            continue;
        }
        if (c == '\\' and i + 1 < args.len) {
            i += 1;
            try buf.writer.writeByte(args[i]);
            in_token = true;
            continue;
        }
        if (std.ascii.isWhitespace(c)) {
            if (in_token) {
                try out.append(a, try buf.toOwnedSlice());
                buf.clearRetainingCapacity();
                in_token = false;
            }
            continue;
        }
        try buf.writer.writeByte(c);
        in_token = true;
    }
    if (in_token) {
        try out.append(a, try buf.toOwnedSlice());
    }
    return out;
}

pub fn renderBody(
    a: Allocator,
    body: []const u8,
    raw_args: []const u8,
    skill_dir: []const u8,
    session_id: []const u8,
) ![]u8 {
    const trimmed_args = std.mem.trim(u8, raw_args, " \r\n\t");
    var positional = try splitShellArgs(a, trimmed_args);
    defer {
        for (positional.items) |p| a.free(p);
        positional.deinit(a);
    }

    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    const w = &out.writer;

    var saw_arg_placeholder = false;
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] != '$') {
            try w.writeByte(body[i]);
            i += 1;
            continue;
        }
        const rest = body[i..];
        if (std.mem.startsWith(u8, rest, "${PYLON_SKILL_DIR}")) {
            try w.writeAll(skill_dir);
            i += "${PYLON_SKILL_DIR}".len;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "${CLAUDE_SKILL_DIR}")) {
            try w.writeAll(skill_dir);
            i += "${CLAUDE_SKILL_DIR}".len;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "${PYLON_SESSION_ID}")) {
            try w.writeAll(session_id);
            i += "${PYLON_SESSION_ID}".len;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "${CLAUDE_SESSION_ID}")) {
            try w.writeAll(session_id);
            i += "${CLAUDE_SESSION_ID}".len;
            continue;
        }
        if (std.mem.startsWith(u8, rest, "$ARGUMENTS[")) {
            const after = rest["$ARGUMENTS[".len..];
            if (std.mem.indexOfScalar(u8, after, ']')) |close| {
                if (std.fmt.parseInt(usize, after[0..close], 10)) |idx| {
                    saw_arg_placeholder = true;
                    if (idx < positional.items.len) try w.writeAll(positional.items[idx]);
                    i += "$ARGUMENTS[".len + close + 1;
                    continue;
                } else |_| {}
            }
        }
        if (std.mem.startsWith(u8, rest, "$ARGUMENTS")) {
            const after_idx = "$ARGUMENTS".len;
            if (after_idx == rest.len or !(std.ascii.isAlphanumeric(rest[after_idx]) or rest[after_idx] == '_')) {
                saw_arg_placeholder = true;
                try w.writeAll(trimmed_args);
                i += after_idx;
                continue;
            }
        }
        if (rest.len > 1 and std.ascii.isDigit(rest[1])) {
            var end: usize = 1;
            while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
            if (end == rest.len or !(std.ascii.isAlphabetic(rest[end]) or rest[end] == '_')) {
                if (std.fmt.parseInt(usize, rest[1..end], 10)) |idx| {
                    saw_arg_placeholder = true;
                    if (idx < positional.items.len) try w.writeAll(positional.items[idx]);
                    i += end;
                    continue;
                } else |_| {}
            }
        }
        try w.writeByte('$');
        i += 1;
    }

    if (trimmed_args.len > 0 and !saw_arg_placeholder) {
        if (out.written().len > 0) {
            if (!std.mem.endsWith(u8, out.written(), "\n")) try w.writeByte('\n');
            try w.writeByte('\n');
        }
        try w.print("ARGUMENTS: {s}", .{trimmed_args});
    }

    return out.toOwnedSlice();
}

// ------------------------------------------------------------ index & json

pub const PromptIndex = struct {
    text: []u8,
    truncated: bool,

    pub fn deinit(self: *PromptIndex, a: Allocator) void {
        a.free(self.text);
        self.* = undefined;
    }
};

const INDEX_HEADER =
    \\## Skills
    \\Before working on a task that matches a skill below, load it with `await skills.invoke(name, args=None)`; its instructions are added to the conversation.
    \\
;

pub fn formatPromptIndex(a: Allocator, disc: *const DiscoveryResult) !PromptIndex {
    var visible: std.ArrayList(*const SkillRecord) = .empty;
    defer visible.deinit(a);
    for (disc.skills.items) |*sk| {
        if (sk.valid and sk.shadowed_by == null and sk.visibility.modelVisible()) {
            try visible.append(a, sk);
        }
    }
    if (visible.items.len == 0) {
        return .{ .text = try a.dupe(u8, ""), .truncated = false };
    }

    var full: std.Io.Writer.Allocating = .init(a);
    errdefer full.deinit();
    try full.writer.writeAll(INDEX_HEADER);
    for (visible.items) |sk| {
        const clean = try collapseWhitespace(a, sk.description);
        defer a.free(clean);
        try full.writer.print("- {s}: ", .{sk.name});
        try writeCappedChars(&full.writer, clean, MAX_INDEX_DESC_CHARS);
        try full.writer.writeByte('\n');
    }
    if (full.written().len <= MAX_INDEX_BYTES) {
        return .{ .text = try full.toOwnedSlice(), .truncated = false };
    }
    full.deinit();

    // Budget exceeded: degrade to names only.
    var compact: std.Io.Writer.Allocating = .init(a);
    errdefer compact.deinit();
    try compact.writer.writeAll(INDEX_HEADER);
    for (visible.items) |sk| {
        try compact.writer.print("- {s}\n", .{sk.name});
    }
    try compact.writer.writeAll("Descriptions omitted: call `skills.list()`\n");
    return .{ .text = try compact.toOwnedSlice(), .truncated = true };
}

fn collapseWhitespace(a: Allocator, s: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    var prev_space = true;
    for (s) |c| {
        if (c == '\r' or c == '\n' or c == '\t' or c == ' ') {
            if (!prev_space) {
                try aw.writer.writeByte(' ');
                prev_space = true;
            }
        } else {
            try aw.writer.writeByte(c);
            prev_space = false;
        }
    }
    const out = aw.written();
    const end = if (out.len > 0 and out[out.len - 1] == ' ') out.len - 1 else out.len;
    return a.dupe(u8, out[0..end]);
}

fn writeCappedChars(w: *std.Io.Writer, s: []const u8, max_chars: usize) !void {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const next_i = @min(i + n, s.len);
        if (count >= max_chars) {
            try w.writeAll("…");
            return;
        }
        try w.writeAll(s[i..next_i]);
        count += 1;
        i = next_i;
    }
}

pub fn stateJson(a: Allocator, disc: *const DiscoveryResult, index_truncated: bool, applied: ?[]const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    errdefer aw.deinit();
    const w = &aw.writer;

    var model_vis: usize = 0;
    var total_active: usize = 0;
    for (disc.skills.items) |sk| {
        if (sk.shadowed_by == null) {
            total_active += 1;
            if (sk.valid and sk.visibility.modelVisible()) model_vis += 1;
        }
    }

    try w.print("{{\"model_visible\":{d},\"total\":{d},\"skills_count\":{d},\"index_truncated\":{s}", .{
        model_vis,
        total_active,
        model_vis,
        if (index_truncated) "true" else "false",
    });
    if (applied) |app| {
        try w.writeAll(",\"applied\":");
        try frames.writeJsonString(w, app);
    }
    try w.writeAll(",\"diagnostics\":[");
    for (disc.diagnostics.items, 0..) |d, i| {
        if (i > 0) try w.writeByte(',');
        try frames.writeJsonString(w, d);
    }
    try w.writeAll("],\"skills\":[");
    for (disc.skills.items, 0..) |sk, i| {
        if (i > 0) try w.writeByte(',');
        var o = try frames.JsonObject.init(a);
        defer o.deinit();
        try o.str("name", sk.name);
        try o.str("source", sk.source.toString());
        try o.str("dir", sk.dir);
        try o.str("path", sk.path);
        try o.str("description", sk.description);
        try o.optStr("argument_hint", sk.argument_hint);
        try o.str("context", sk.context.toString());
        try o.str("visibility", sk.visibility.toString());
        try o.str("visibility_origin", sk.visibility_origin.toString());
        try o.boolean("valid", sk.valid);
        try o.optStr("error", sk.error_msg);
        try o.optStr("shadowed_by", if (sk.shadowed_by) |s| s.toString() else null);
        try o.str("body", sk.body);

        var ig: std.Io.Writer.Allocating = .init(a);
        defer ig.deinit();
        try ig.writer.writeByte('[');
        for (sk.ignored_fields.items, 0..) |f, j| {
            if (j > 0) try ig.writer.writeByte(',');
            try frames.writeJsonString(&ig.writer, f);
        }
        try ig.writer.writeByte(']');
        try o.raw("ignored_fields", ig.written());

        const obj = try o.finish();
        defer a.free(obj);
        try w.writeAll(obj);
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

// --------------------------------------------------------------------- tests

test "parseSkillDocument handles valid frontmatter, legacy fallback, and invalid YAML subsets" {
    const a = std.testing.allocator;

    // 1. Valid frontmatter with quotes, bools, flow list ignored fields
    var r1 = parseSkillDocument(a, "dir-name",
        \\---
        \\name: release-notes
        \\description: "Draft release notes: \"v1\""
        \\argument-hint: "[version]"
        \\disable-model-invocation: true
        \\user-invocable: true
        \\context: fork
        \\allowed-tools: [Bash, Read]
        \\model: sonnet
        \\---
        \\Body line 1
        \\
    , .{});
    defer r1.deinit(a);
    try std.testing.expect(r1 == .ok);
    try std.testing.expectEqualStrings("release-notes", r1.ok.name);
    try std.testing.expectEqualStrings("Draft release notes: \"v1\"", r1.ok.description);
    try std.testing.expectEqualStrings("[version]", r1.ok.argument_hint.?);
    try std.testing.expectEqual(Visibility.manual, r1.ok.fm_visibility);
    try std.testing.expectEqual(ContextMode.fork, r1.ok.context);
    try std.testing.expectEqualStrings("Body line 1\n", r1.ok.body);
    try std.testing.expectEqual(@as(usize, 2), r1.ok.ignored_fields.items.len);

    // 2. Legacy format without frontmatter
    var r2 = parseSkillDocument(a, "zig-tips", "# Zig tips\nUse zig build test.\n", .{});
    defer r2.deinit(a);
    try std.testing.expect(r2 == .ok);
    try std.testing.expectEqualStrings("zig-tips", r2.ok.name);
    try std.testing.expectEqualStrings("Zig tips", r2.ok.description);

    // 3. Require frontmatter rejects legacy format
    var r3 = parseSkillDocument(a, "zig-tips", "# Zig tips\nBody", .{ .require_frontmatter = true });
    defer r3.deinit(a);
    try std.testing.expect(r3 == .err);

    // 4. Block scalar fails with line number
    var r4 = parseSkillDocument(a, "bad",
        \\---
        \\name: bad
        \\description: |
        \\  multiline
        \\---
        \\Body
    , .{});
    defer r4.deinit(a);
    try std.testing.expect(r4 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r4.err, "Line 3") != null);

    // 5. Nested mapping fails with line number
    var r5 = parseSkillDocument(a, "nested",
        \\---
        \\name: nested
        \\hooks:
        \\  pre: cmd
        \\---
        \\Body
    , .{});
    defer r5.deinit(a);
    try std.testing.expect(r5 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r5.err, "Line 4") != null);

    // 6. Over-long description is rejected, never silently truncated
    const long_desc = "a" ** 1025;
    const doc6 = try std.fmt.allocPrint(a, "---\nname: long\ndescription: {s}\n---\nBody\n", .{long_desc});
    defer a.free(doc6);
    var r6 = parseSkillDocument(a, "long", doc6, .{});
    defer r6.deinit(a);
    try std.testing.expect(r6 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r6.err, "1024") != null);
}

test "resolveVisibility merges 4 layers with exact > longest prefix > wildcard" {
    const user_rules = [_]VisibilityRule{
        .{ .pattern = @constCast("*"), .value = .manual },
        .{ .pattern = @constCast("deploy-*"), .value = .off },
        .{ .pattern = @constCast("deploy-prod"), .value = .auto },
    };
    const proj_rules = [_]VisibilityRule{
        .{ .pattern = @constCast("deploy-*"), .value = .model },
    };
    const sess_rules = [_]VisibilityRule{
        .{ .pattern = @constCast("deploy-prod"), .value = .manual },
    };

    const a1 = resolveVisibility("other", .auto, false, &user_rules, &proj_rules, &sess_rules);
    try std.testing.expectEqual(Visibility.manual, a1.value);
    try std.testing.expectEqual(VisibilityOrigin.user, a1.origin);

    const a2 = resolveVisibility("deploy-staging", .auto, false, &user_rules, &proj_rules, &sess_rules);
    try std.testing.expectEqual(Visibility.model, a2.value);
    try std.testing.expectEqual(VisibilityOrigin.project, a2.origin);

    const a3 = resolveVisibility("deploy-prod", .auto, false, &user_rules, &proj_rules, &sess_rules);
    try std.testing.expectEqual(Visibility.manual, a3.value);
    try std.testing.expectEqual(VisibilityOrigin.session, a3.origin);
}

test "renderBody substitutes arguments, positional args, dirs, and appends trailing ARGUMENTS" {
    const a = std.testing.allocator;

    const r1 = try renderBody(
        a,
        "Dir=${PYLON_SKILL_DIR} CDir=${CLAUDE_SKILL_DIR} Sess=${PYLON_SESSION_ID} CS=${CLAUDE_SESSION_ID}\nAll=$ARGUMENTS\n0=$0 1=$ARGUMENTS[1] 2=$2",
        "first \"two words\" third",
        "/ws/.pylon/skills/demo",
        "sess-42",
    );
    defer a.free(r1);
    try std.testing.expectEqualStrings(
        "Dir=/ws/.pylon/skills/demo CDir=/ws/.pylon/skills/demo Sess=sess-42 CS=sess-42\nAll=first \"two words\" third\n0=first 1=two words 2=third",
        r1,
    );

    const r2 = try renderBody(a, "Do the thing.", "v1.2.3", "/dir", "s1");
    defer a.free(r2);
    try std.testing.expectEqualStrings("Do the thing.\n\nARGUMENTS: v1.2.3", r2);

    // No args and $ARGUMENTS present -> empty string, nothing appended
    const r3 = try renderBody(a, "Target=$ARGUMENTS", "", "/dir", "s1");
    defer a.free(r3);
    try std.testing.expectEqualStrings("Target=", r3);
}

test "discover handles multi-source precedence, symlinks outside workspace, and 8KB index cap" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    const home = try std.fmt.allocPrint(a, "{s}/home", .{base});
    defer a.free(home);
    const claude_home = try std.fmt.allocPrint(a, "{s}/claude_home", .{base});
    defer a.free(claude_home);
    const ws = try std.fmt.allocPrint(a, "{s}/ws", .{base});
    defer a.free(ws);
    const outside = try std.fmt.allocPrint(a, "{s}/outside_skill", .{base});
    defer a.free(outside);

    try tmp.dir.createDirPath(io, "home/skills/shared");
    try tmp.dir.createDirPath(io, "claude_home/skills/claude-only");
    try tmp.dir.createDirPath(io, "ws/.pylon/skills/shared");
    try tmp.dir.createDirPath(io, "ws/.claude/skills");
    try tmp.dir.createDirPath(io, "outside_skill");

    const write = struct {
        fn f(al: Allocator, io2: std.Io, dir: []const u8, file: []const u8, data: []const u8) !void {
            const p = try std.fmt.allocPrint(al, "{s}/{s}", .{ dir, file });
            defer al.free(p);
            var fh = try std.Io.Dir.cwd().createFile(io2, p, .{ .truncate = true });
            defer fh.close(io2);
            try fh.writeStreamingAll(io2, data);
        }
    }.f;

    try write(a, io, home, "skills/shared/SKILL.md", "---\nname: shared\ndescription: user wins\n---\nuser body\n");
    try write(a, io, claude_home, "skills/claude-only/SKILL.md", "---\nname: claude-only\ndescription: from claude home\n---\nclaude body\n");
    try write(a, io, ws, ".pylon/skills/shared/SKILL.md", "---\nname: shared\ndescription: project shadowed\n---\nproj body\n");
    try write(a, io, outside, "SKILL.md", "---\nname: escape\ndescription: outside\n---\n");

    const esc_link = try std.fmt.allocPrint(a, "{s}/.claude/skills/escape", .{ws});
    defer a.free(esc_link);
    try std.Io.Dir.symLinkAbsolute(io, outside, esc_link, .{ .is_directory = true });

    var disc = try discover(a, io, ws, home, claude_home, &.{});
    defer disc.deinit(a);

    // escape symlink outside workspace was skipped; shared (user), shared (project shadowed), claude-only remain
    try std.testing.expectEqual(@as(usize, 3), disc.skills.items.len);
    const active_shared = disc.findActive("shared").?;
    try std.testing.expectEqual(Source.user, active_shared.source);
    try std.testing.expectEqualStrings("user wins", active_shared.description);
    var saw_shadowed = false;
    for (disc.skills.items) |sk| {
        if (std.mem.eql(u8, sk.name, "shared") and sk.shadowed_by != null) {
            saw_shadowed = true;
            try std.testing.expectEqual(Source.user, sk.shadowed_by.?);
            try std.testing.expectEqual(Source.project, sk.source);
        }
    }
    try std.testing.expect(saw_shadowed);

    // Budget cap test: add enough skills to exceed 8KB
    var big_disc: DiscoveryResult = .{};
    defer big_disc.deinit(a);
    const desc_250 = "d" ** 250;
    for (0..40) |idx| {
        try big_disc.skills.append(a, .{
            .name = try std.fmt.allocPrint(a, "skill-{d:0>2}", .{idx}),
            .source = .project,
            .dir = try a.dupe(u8, "/ws"),
            .path = try a.dupe(u8, "/ws/SKILL.md"),
            .description = try a.dupe(u8, desc_250),
            .body = try a.dupe(u8, "body"),
        });
    }
    var idx_res = try formatPromptIndex(a, &big_disc);
    defer idx_res.deinit(a);
    try std.testing.expect(idx_res.truncated);
    try std.testing.expect(std.mem.indexOf(u8, idx_res.text, "Descriptions omitted: call `skills.list()`") != null);
}
