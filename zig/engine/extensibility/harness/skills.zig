const std = @import("std");
const frames = @import("../../../core/protocol/frames.zig");
const policy = @import("../../policy/policy.zig");
const plugins = @import("../plugins/store.zig");

const Allocator = std.mem.Allocator;

pub const MAX_SKILL_BYTES = 256 * 1024;
pub const MAX_DESC_CHARS = 1024;
pub const MAX_INDEX_DESC_CHARS = 250;
pub const MAX_INDEX_BYTES = 8 * 1024;

const Resources = @import("../../../core/protocol/launch.zig").Resources;

pub const Source = enum {
    explicit,
    user,
    claude_user,
    plugin_user,
    project,
    claude_project,
    agents_project,
    prime_project,
    plugin_project,
    bundled,

    pub fn toString(self: Source) []const u8 {
        return @tagName(self);
    }

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .explicit => "explicit path",
            .user => "user (~/.pylon/skills)",
            .claude_user => "claude_user (~/.claude/skills)",
            .plugin_user => "plugin (user)",
            .bundled => "bundled (pylond)",
            .agents_project => "project (.agents/skills)",
            .prime_project => "project (.prime/agent/prompts)",
            .project => "project (.pylon)",
            .claude_project => "claude_project (.claude/skills)",
            .plugin_project => "plugin (project)",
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

pub const Kind = enum { skill, prompt, command };

pub const SkillRecord = struct {
    kind: Kind = .skill,
    /// Explicitly invoked user-owned Python entry point.
    entrypoint: ?[]u8 = null,
    name: []u8,
    source: Source,
    dir: []u8,
    path: []u8,
    directory_backed: bool = true,
    description: []u8,
    argument_hint: ?[]u8 = null,
    context: ContextMode = .@"inline",
    body: []u8,
    visibility: Visibility = .auto,
    visibility_origin: VisibilityOrigin = .default,
    valid: bool = true,
    error_msg: ?[]u8 = null,
    shadowed_by: ?Source = null,
    plugin_name: ?[]u8 = null,
    ignored_fields: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *SkillRecord, a: Allocator) void {
        a.free(self.name);
        if (self.entrypoint) |path| a.free(path);
        a.free(self.dir);
        a.free(self.path);
        a.free(self.description);
        if (self.argument_hint) |h| a.free(h);
        a.free(self.body);
        if (self.error_msg) |e| a.free(e);
        if (self.plugin_name) |p| a.free(p);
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
        if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
            const plug = name[0..colon];
            const sk_name = name[colon + 1 ..];
            for (self.skills.items) |*sk| {
                if (sk.valid and sk.shadowed_by == null and sk.plugin_name != null and
                    std.mem.eql(u8, sk.plugin_name.?, plug) and std.mem.eql(u8, sk.name, sk_name))
                    return sk;
            }
            for (self.skills.items) |*sk| {
                if (sk.valid and sk.plugin_name != null and
                    std.mem.eql(u8, sk.plugin_name.?, plug) and std.mem.eql(u8, sk.name, sk_name))
                    return sk;
            }
            for (self.skills.items) |*sk| {
                if (!sk.valid and sk.plugin_name != null and
                    std.mem.eql(u8, sk.plugin_name.?, plug) and std.mem.eql(u8, sk.name, sk_name))
                    return sk;
            }
            return null;
        }
        for (self.skills.items) |*sk| {
            if (sk.valid and sk.shadowed_by == null and std.mem.eql(u8, sk.name, name)) return sk;
        }
        for (self.skills.items) |*sk| {
            if (!sk.valid and std.mem.eql(u8, sk.name, name)) return sk;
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

const FmLine = struct { no: usize, text: []const u8 };

const BlockChomp = enum { clip, strip, keep };
const BlockHeader = struct { folded: bool, chomp: BlockChomp, explicit_indent: ?usize };

fn stripInlineComment(raw: []const u8) []const u8 {
    const tr = std.mem.trim(u8, raw, " \t");
    if (tr.len == 0 or tr[0] == '#') return "";
    var i: usize = 1;
    while (i < tr.len) : (i += 1) {
        if (tr[i] == '#' and (tr[i - 1] == ' ' or tr[i - 1] == '\t')) {
            return std.mem.trimEnd(u8, tr[0..i], " \t");
        }
    }
    return tr;
}

fn parseBlockScalarHeader(val: []const u8) ?BlockHeader {
    if (val.len == 0) return null;
    if (val[0] != '|' and val[0] != '>') return null;
    var header = BlockHeader{
        .folded = val[0] == '>',
        .chomp = .clip,
        .explicit_indent = null,
    };
    var saw_chomp = false;
    var saw_indent = false;
    for (val[1..]) |c| {
        if (c == '-' or c == '+') {
            if (saw_chomp) return null;
            saw_chomp = true;
            header.chomp = if (c == '-') .strip else .keep;
        } else if (c >= '1' and c <= '9') {
            if (saw_indent) return null;
            saw_indent = true;
            header.explicit_indent = c - '0';
        } else {
            return null;
        }
    }
    return header;
}

fn leadingIndent(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) : (n += 1) {}
    return n;
}

fn isYamlSequenceLine(line: []const u8) bool {
    return line.len > 0 and line[0] == '-' and (line.len == 1 or line[1] == ' ' or line[1] == '\t');
}

fn consumeBlockScalar(
    a: Allocator,
    lines: []const FmLine,
    start_idx: usize,
    header: BlockHeader,
    capture: bool,
    trim_trailing_nl: bool,
) !struct { value: ?[]u8, next_idx: usize } {
    var j = start_idx + 1;
    var first_non_blank_indent: ?usize = null;
    while (j < lines.len) : (j += 1) {
        const line = lines[j].text;
        const tr = std.mem.trim(u8, line, " \t");
        if (tr.len == 0) continue;
        if (line[0] != ' ' and line[0] != '\t') break;
        if (first_non_blank_indent == null) {
            first_non_blank_indent = leadingIndent(line);
        }
    }
    if (!capture) return .{ .value = null, .next_idx = j };

    const end_idx = j;
    var content_end = end_idx;
    while (content_end > start_idx + 1 and std.mem.trim(u8, lines[content_end - 1].text, " \t").len == 0) {
        content_end -= 1;
    }
    const trailing_blanks = end_idx - content_end;
    if (content_end == start_idx + 1) {
        // Only blank lines (or no lines at all)
        if (header.chomp == .keep and !trim_trailing_nl and trailing_blanks > 0) {
            const buf = try a.alloc(u8, trailing_blanks);
            @memset(buf, '\n');
            return .{ .value = buf, .next_idx = end_idx };
        }
        return .{ .value = try a.dupe(u8, ""), .next_idx = end_idx };
    }

    const base_indent = header.explicit_indent orelse first_non_blank_indent orelse 0;

    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();

    if (!header.folded) {
        var k = start_idx + 1;
        while (k < content_end) : (k += 1) {
            if (k > start_idx + 1) try out.writer.writeByte('\n');
            const line = lines[k].text;
            const tr = std.mem.trim(u8, line, " \t");
            if (tr.len == 0) {
                const strip_n = @min(base_indent, line.len);
                try out.writer.writeAll(line[strip_n..]);
            } else {
                const strip_n = @min(base_indent, leadingIndent(line));
                try out.writer.writeAll(line[strip_n..]);
            }
        }
    } else {
        var k = start_idx + 1;
        var prev_was_normal = false;
        var pending_blanks: usize = 0;
        while (k < content_end) : (k += 1) {
            const line = lines[k].text;
            const tr = std.mem.trim(u8, line, " \t");
            if (tr.len == 0) {
                pending_blanks += 1;
                continue;
            }
            const ind = leadingIndent(line);
            const strip_n = @min(base_indent, ind);
            const stripped = line[strip_n..];
            const more_indented = ind > base_indent;

            if (pending_blanks > 0) {
                var b: usize = 0;
                const nl_count = if (out.written().len == 0 or (prev_was_normal and !more_indented)) pending_blanks else pending_blanks + 1;
                while (b < nl_count) : (b += 1) try out.writer.writeByte('\n');
                pending_blanks = 0;
            } else if (out.written().len > 0) {
                if (prev_was_normal and !more_indented) {
                    try out.writer.writeByte(' ');
                } else {
                    try out.writer.writeByte('\n');
                }
            }
            try out.writer.writeAll(stripped);
            prev_was_normal = !more_indented;
        }
    }

    if (!trim_trailing_nl) {
        switch (header.chomp) {
            .strip => {},
            .clip => try out.writer.writeByte('\n'),
            .keep => {
                var b: usize = 0;
                while (b < 1 + trailing_blanks) : (b += 1) try out.writer.writeByte('\n');
            },
        }
    }

    return .{ .value = try out.toOwnedSlice(), .next_idx = end_idx };
}

fn consumeNestedBlock(lines: []const FmLine, start_idx: usize) struct { has_nested: bool, first_nested_no: usize, next_idx: usize } {
    var j = start_idx + 1;
    var has_nested = false;
    var first_nested_no: usize = 0;
    while (j < lines.len) : (j += 1) {
        const nxt = lines[j].text;
        const ntr = std.mem.trim(u8, nxt, " \t");
        if (ntr.len == 0 or ntr[0] == '#') continue;
        if (nxt[0] == ' ' or nxt[0] == '\t' or isYamlSequenceLine(nxt)) {
            if (!has_nested) {
                has_nested = true;
                first_nested_no = lines[j].no;
            }
            continue;
        }
        break;
    }
    return .{ .has_nested = has_nested, .first_nested_no = first_nested_no, .next_idx = j };
}

fn skipIndentedContinuation(lines: []const FmLine, start_idx: usize) usize {
    var j = start_idx + 1;
    while (j < lines.len) : (j += 1) {
        const nxt = lines[j].text;
        const ntr = std.mem.trim(u8, nxt, " \t");
        if (ntr.len == 0 or ntr[0] == '#') continue;
        if (nxt[0] == ' ' or nxt[0] == '\t') continue;
        break;
    }
    return j;
}

fn consumePlainContinuation(a: Allocator, lines: []const FmLine, start_idx: usize, first_val: []const u8) !struct { value: []u8, next_idx: usize } {
    const end_idx = skipIndentedContinuation(lines, start_idx);
    // Check if there are actually any non-blank, non-comment indented lines before end_idx.
    var has_cont = false;
    for (lines[start_idx + 1 .. end_idx]) |ln| {
        const tr = std.mem.trim(u8, ln.text, " \t");
        if (tr.len > 0 and tr[0] != '#') {
            has_cont = true;
            break;
        }
    }
    if (!has_cont) {
        return .{ .value = try a.dupe(u8, first_val), .next_idx = end_idx };
    }

    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try out.writer.writeAll(first_val);

    var blank_run: usize = 0;
    for (lines[start_idx + 1 .. end_idx]) |ln| {
        const tr = std.mem.trim(u8, ln.text, " \t");
        if (tr.len == 0) {
            blank_run += 1;
            continue;
        }
        if (tr[0] == '#') continue;
        const clean = stripInlineComment(tr);
        if (clean.len == 0) continue;
        if (blank_run > 0) {
            var b: usize = 0;
            while (b < blank_run) : (b += 1) try out.writer.writeByte('\n');
            blank_run = 0;
        } else {
            try out.writer.writeByte(' ');
        }
        try out.writer.writeAll(clean);
    }
    return .{ .value = try out.toOwnedSlice(), .next_idx = end_idx };
}

fn consumeFlowCollection(lines: []const FmLine, start_idx: usize, first_val: []const u8) !usize {
    var stack: [64]u8 = undefined;
    var depth: usize = 0;
    var in_single = false;
    var in_double = false;
    var escaped = false;

    var j = start_idx;
    while (j < lines.len) : (j += 1) {
        const segment = if (j == start_idx) first_val else std.mem.trim(u8, lines[j].text, " \t");
        var i: usize = 0;
        while (i < segment.len) : (i += 1) {
            const c = segment[i];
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
                if (c == '\'') {
                    if (i + 1 < segment.len and segment[i + 1] == '\'') {
                        i += 1;
                    } else {
                        in_single = false;
                    }
                }
                continue;
            }
            if (c == '#') {
                // Comment to end of line when preceded by whitespace or at start of continuation line
                if (i == 0 or segment[i - 1] == ' ' or segment[i - 1] == '\t') break;
            } else if (c == '"') {
                in_double = true;
            } else if (c == '\'') {
                in_single = true;
            } else if (c == '[' or c == '{') {
                if (depth >= stack.len) return error.InvalidYamlValue;
                stack[depth] = if (c == '[') ']' else '}';
                depth += 1;
            } else if (c == ']' or c == '}') {
                if (depth == 0 or stack[depth - 1] != c) return error.InvalidYamlValue;
                depth -= 1;
                if (depth == 0) {
                    const tail = std.mem.trim(u8, segment[i + 1 ..], " \t");
                    if (tail.len > 0 and tail[0] != '#') return error.InvalidYamlValue;
                    return j + 1;
                }
            }
        }
        if (in_double and escaped) return error.InvalidYamlValue;
        if (j == start_idx and depth == 0) return error.InvalidYamlValue;
    }
    return error.InvalidYamlValue;
}

fn yamlHexEscape(raw: []const u8, start: usize, digits: usize) !u21 {
    if (start + digits > raw.len) return error.InvalidYamlValue;
    var value: u32 = 0;
    for (raw[start .. start + digits]) |ch| {
        const d = std.fmt.charToDigit(ch, 16) catch return error.InvalidYamlValue;
        value = value * 16 + d;
    }
    if (value > 0x10FFFF or (value >= 0xD800 and value <= 0xDFFF)) return error.InvalidYamlValue;
    return @intCast(value);
}

fn writeCodepoint(w: *std.Io.Writer, cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return error.InvalidYamlValue;
    try w.writeAll(buf[0..n]);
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
                    '0' => try out.writer.writeByte(0),
                    'a' => try out.writer.writeByte(7),
                    'b' => try out.writer.writeByte(8),
                    't' => try out.writer.writeByte('\t'),
                    'n' => try out.writer.writeByte('\n'),
                    'v' => try out.writer.writeByte(11),
                    'f' => try out.writer.writeByte(12),
                    'r' => try out.writer.writeByte('\r'),
                    'e' => try out.writer.writeByte(27),
                    ' ' => try out.writer.writeByte(' '),
                    '"', '/', '\\' => try out.writer.writeByte(raw[i]),
                    'N' => try writeCodepoint(&out.writer, 0x85),
                    '_' => try writeCodepoint(&out.writer, 0xA0),
                    'L' => try writeCodepoint(&out.writer, 0x2028),
                    'P' => try writeCodepoint(&out.writer, 0x2029),
                    'x', 'u', 'U' => {
                        const digits: usize = switch (raw[i]) {
                            'x' => 2,
                            'u' => 4,
                            else => 8,
                        };
                        const cp = try yamlHexEscape(raw, i + 1, digits);
                        try writeCodepoint(&out.writer, cp);
                        i += 1 + digits;
                        continue;
                    },
                    else => return error.InvalidYamlValue,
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

fn parseScalarString(a: Allocator, raw: []const u8) ![]u8 {
    const tr = std.mem.trim(u8, raw, " \t");
    if (tr.len == 0) return a.dupe(u8, "");
    if (tr[0] == '"' or tr[0] == '\'') return parseQuotedString(a, tr, tr[0]);
    if (tr[0] == '[' or tr[0] == '{') return error.InvalidYamlValue;
    return a.dupe(u8, stripInlineComment(tr));
}

fn parseYamlBool(raw: []const u8) ?bool {
    const tr = stripInlineComment(raw);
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
        if (utf8CharCount(para.written()) >= MAX_DESC_CHARS) break;
    }
    if (para.written().len == 0) return a.dupe(u8, fallback_name);
    const slice = utf8CharPrefix(para.written(), MAX_DESC_CHARS);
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

    var fm_lines: std.ArrayList(FmLine) = .empty;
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

    var idx: usize = 0;
    while (idx < fm_lines.items.len) {
        const entry = fm_lines.items[idx];
        const line = entry.text;
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') {
            idx += 1;
            continue;
        }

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

        const raw_trimmed = std.mem.trim(u8, line[colon + 1 ..], " \t");
        const is_quoted_or_flow = raw_trimmed.len > 0 and (raw_trimmed[0] == '"' or raw_trimmed[0] == '\'' or raw_trimmed[0] == '[' or raw_trimmed[0] == '{');
        const val = if (is_quoted_or_flow) raw_trimmed else stripInlineComment(raw_trimmed);

        if (std.mem.eql(u8, key, "name")) {
            if (parseBlockScalarHeader(val) != null) {
                return parseErr(a, "Line {d}: invalid value for 'name'", .{entry.no});
            }
            if (val.len == 0) {
                const nested = consumeNestedBlock(fm_lines.items, idx);
                if (nested.has_nested) {
                    return parseErr(a, "Line {d}: nested YAML structure for 'name' is not supported", .{nested.first_nested_no});
                }
            }
            const v = parseScalarString(a, val) catch return parseErr(a, "Line {d}: invalid string for 'name'", .{entry.no});
            if (!isValidSkillName(v)) {
                a.free(v);
                return parseErr(a, "Line {d}: invalid skill name (must match [a-z0-9-]{{1,64}})", .{entry.no});
            }
            if (fm_name) |old| a.free(old);
            fm_name = v;
            idx += 1;
        } else if (std.mem.eql(u8, key, "description") or std.mem.eql(u8, key, "argument-hint")) {
            const is_desc = std.mem.eql(u8, key, "description");
            var v: []u8 = undefined;
            var next_idx = idx + 1;
            if (parseBlockScalarHeader(val)) |bh| {
                const blk = consumeBlockScalar(a, fm_lines.items, idx, bh, true, true) catch return parseErr(a, "OutOfMemory", .{});
                v = blk.value.?;
                next_idx = blk.next_idx;
            } else if (val.len == 0) {
                const nested = consumeNestedBlock(fm_lines.items, idx);
                if (nested.has_nested) {
                    return parseErr(a, "Line {d}: nested YAML structure for '{s}' is not supported", .{ nested.first_nested_no, key });
                }
                v = a.dupe(u8, "") catch return parseErr(a, "OutOfMemory", .{});
                next_idx = nested.next_idx;
            } else if (!is_quoted_or_flow) {
                const cont = consumePlainContinuation(a, fm_lines.items, idx, val) catch return parseErr(a, "OutOfMemory", .{});
                v = cont.value;
                next_idx = cont.next_idx;
            } else {
                v = parseScalarString(a, val) catch return parseErr(a, "Line {d}: invalid string for '{s}'", .{ entry.no, key });
            }

            if (is_desc) {
                if (utf8CharCount(v) > MAX_DESC_CHARS) {
                    a.free(v);
                    return parseErr(a, "Line {d}: description exceeds {d} characters", .{ entry.no, MAX_DESC_CHARS });
                }
                if (fm_desc) |old| a.free(old);
                fm_desc = v;
            } else {
                if (arg_hint) |old| a.free(old);
                arg_hint = v;
            }
            idx = next_idx;
        } else if (std.mem.eql(u8, key, "disable-model-invocation")) {
            if (parseBlockScalarHeader(val) != null) {
                return parseErr(a, "Line {d}: 'disable-model-invocation' must be true or false", .{entry.no});
            }
            if (val.len == 0) {
                const nested = consumeNestedBlock(fm_lines.items, idx);
                if (nested.has_nested) {
                    return parseErr(a, "Line {d}: nested YAML structure for 'disable-model-invocation' is not supported", .{nested.first_nested_no});
                }
            }
            disable_model = parseYamlBool(val) orelse return parseErr(a, "Line {d}: 'disable-model-invocation' must be true or false", .{entry.no});
            has_vis_flag = true;
            idx += 1;
        } else if (std.mem.eql(u8, key, "user-invocable")) {
            if (parseBlockScalarHeader(val) != null) {
                return parseErr(a, "Line {d}: 'user-invocable' must be true or false", .{entry.no});
            }
            if (val.len == 0) {
                const nested = consumeNestedBlock(fm_lines.items, idx);
                if (nested.has_nested) {
                    return parseErr(a, "Line {d}: nested YAML structure for 'user-invocable' is not supported", .{nested.first_nested_no});
                }
            }
            user_invocable = parseYamlBool(val) orelse return parseErr(a, "Line {d}: 'user-invocable' must be true or false", .{entry.no});
            has_vis_flag = true;
            idx += 1;
        } else if (std.mem.eql(u8, key, "context")) {
            if (parseBlockScalarHeader(val) != null) {
                return parseErr(a, "Line {d}: 'context' must be 'inline' or 'fork'", .{entry.no});
            }
            if (val.len == 0) {
                const nested = consumeNestedBlock(fm_lines.items, idx);
                if (nested.has_nested) {
                    return parseErr(a, "Line {d}: nested YAML structure for 'context' is not supported", .{nested.first_nested_no});
                }
            }
            const v = parseScalarString(a, val) catch return parseErr(a, "Line {d}: invalid string for 'context'", .{entry.no});
            defer a.free(v);
            if (std.mem.eql(u8, v, "inline")) {
                ctx_mode = .@"inline";
            } else if (std.mem.eql(u8, v, "fork")) {
                ctx_mode = .fork;
            } else {
                return parseErr(a, "Line {d}: 'context' must be 'inline' or 'fork'", .{entry.no});
            }
            idx += 1;
        } else {
            const is_claude_ignored = std.mem.eql(u8, key, "allowed-tools") or
                std.mem.eql(u8, key, "hooks") or
                std.mem.eql(u8, key, "model") or
                std.mem.eql(u8, key, "agent");

            if (parseBlockScalarHeader(val)) |bh| {
                const blk = consumeBlockScalar(a, fm_lines.items, idx, bh, false, false) catch return parseErr(a, "OutOfMemory", .{});
                idx = blk.next_idx;
            } else if (val.len > 0 and (val[0] == '[' or val[0] == '{')) {
                idx = consumeFlowCollection(fm_lines.items, idx, raw_trimmed) catch {
                    return parseErr(a, "Line {d}: invalid YAML flow collection for '{s}'", .{ entry.no, key });
                };
            } else if (val.len == 0) {
                idx = consumeNestedBlock(fm_lines.items, idx).next_idx;
            } else if (val[0] == '"' or val[0] == '\'') {
                const tmp = parseQuotedString(a, raw_trimmed, raw_trimmed[0]) catch {
                    return parseErr(a, "Line {d}: unsupported YAML value for '{s}'", .{ entry.no, key });
                };
                a.free(tmp);
                idx += 1;
            } else {
                idx = skipIndentedContinuation(fm_lines.items, idx);
            }

            if (is_claude_ignored) {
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
        if (fm_desc == null or std.mem.trim(u8, fm_desc.?, " \t\r\n").len == 0) {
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
    return discoverConfigured(a, io, workspace, home_dir, claude_home, session_rules, .{});
}

pub fn discoverConfigured(a: Allocator, io: std.Io, workspace: []const u8, home_dir: []const u8, claude_home: ?[]const u8, session_rules: []const VisibilityRule, resources: Resources) !DiscoveryResult {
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
        base: ?[]const u8,
        directory: []const u8,
        kind: Kind = .skill,
        project: bool = false,
    };
    const claude_user = if (claude_compat) claude_home else null;
    const claude_project = if (claude_compat) workspace else null;

    var plug_disc = try plugins.discoverInstalled(a, io, workspace, home_dir);
    defer plug_disc.deinit(a);
    for (plug_disc.diagnostics.items) |d| {
        try res.diagnostics.append(a, try a.dupe(u8, d));
    }

    var settings_arena = std.heap.ArenaAllocator.init(a);
    defer settings_arena.deinit();
    const settings = resource_settings.Settings.load(settings_arena.allocator(), io, home_dir, workspace) catch |err| blk: {
        try res.diagnostics.append(a, try a.print("Unable to read resources.json: {s}", .{@errorName(err)}));
        break :blk resource_settings.Settings{ .user = .{}, .project = .{} };
    };
    var catalog = Catalog{
        .settings = settings,
        .a = a,
        .io = io,
        .home = home_dir,
        .records = &res.skills,
        .user_rules = user_layer.rules.items,
        .project_rules = proj_layer.rules.items,
        .session_rules = session_rules,
    };
    defer catalog.winners.deinit(a);
    // Explicit paths are additive and still work with discovery disabled.
    for (resources.skills) |path| try scanExplicit(a, io, workspace, &res, &catalog, path, .skill);
    for (resources.templates) |path| try scanExplicit(a, io, workspace, &res, &catalog, path, .prompt);
    catalog.resources = resources;

    // 1. Personal roots
    const personal_roots = [_]ScanRoot{
        .{ .source = .user, .base = home_dir, .directory = "skills" },
        .{ .source = .user, .base = home_dir, .directory = "prompts", .kind = .prompt },
        .{ .source = .claude_user, .base = claude_user, .directory = "skills" },
        .{ .source = .claude_user, .base = claude_user, .directory = "commands", .kind = .command },
    };
    for (personal_roots) |scan| {
        const base = scan.base orelse continue;
        try scanDirectory(a, io, workspace, &res, &catalog, scan.source, scan.kind, base, scan.directory, scan.project, null, null);
    }

    // 2. Enabled user plugins
    for (plug_disc.plugins.items) |*p| {
        if (!p.enabled or p.scope != .user) continue;
        try scanDirectory(a, io, workspace, &res, &catalog, .plugin_user, .skill, p.root_dir, p.manifest.skills_dir, false, p.name, p.root_dir);
        try scanDirectory(a, io, workspace, &res, &catalog, .plugin_user, .prompt, p.root_dir, p.manifest.prompts_dir, false, p.name, p.root_dir);
        try scanDirectory(a, io, workspace, &res, &catalog, .plugin_user, .command, p.root_dir, p.manifest.commands_dir, false, p.name, p.root_dir);
    }

    // 3. Project roots
    const project_roots = [_]ScanRoot{
        .{ .source = .project, .base = workspace, .directory = ".pylon/skills", .project = true },
        .{ .source = .project, .base = workspace, .directory = ".pylon/prompts", .kind = .prompt, .project = true },
        .{ .source = .agents_project, .base = workspace, .directory = ".agents/skills", .project = true },
        .{ .source = .claude_project, .base = claude_project, .directory = ".claude/skills", .project = true },
        .{ .source = .claude_project, .base = claude_project, .directory = ".claude/commands", .kind = .command, .project = true },
        .{ .source = .prime_project, .base = workspace, .directory = ".prime/agent/prompts", .kind = .prompt, .project = true },
    };
    for (project_roots) |scan| {
        const base = scan.base orelse continue;
        try scanDirectory(a, io, workspace, &res, &catalog, scan.source, scan.kind, base, scan.directory, scan.project, null, null);
    }

    // 4. Enabled project plugins
    for (plug_disc.plugins.items) |*p| {
        if (!p.enabled or p.scope != .project) continue;
        // Project plugins are workspace-writable: keep the workspace boundary
        // so a symlinked skill cannot point outside it.
        try scanDirectory(a, io, workspace, &res, &catalog, .plugin_project, .skill, p.root_dir, p.manifest.skills_dir, true, p.name, p.root_dir);
        try scanDirectory(a, io, workspace, &res, &catalog, .plugin_project, .prompt, p.root_dir, p.manifest.prompts_dir, true, p.name, p.root_dir);
        try scanDirectory(a, io, workspace, &res, &catalog, .plugin_project, .command, p.root_dir, p.manifest.commands_dir, true, p.name, p.root_dir);
    }

    inline for (resource_settings.bundled) |name| {
        if (!resources.no_skills and settings.enabled("builtin", "skills", name)) {
            const dir = try a.dupe(u8, "builtin://skills/" ++ name);
            errdefer a.free(dir);
            const path = try a.dupe(u8, "builtin://skills/" ++ name ++ "/SKILL.md");
            errdefer a.free(path);
            const content = @embedFile("bundled/" ++ name ++ "/SKILL.md");
            try catalog.add(.bundled, .skill, dir, path, name, parseSkillDocument(a, name, content, .{ .require_frontmatter = true }), null, null);
        }
    }

    std.mem.sort(SkillRecord, res.skills.items, {}, struct {
        fn lt(_: void, x: SkillRecord, y: SkillRecord) bool {
            const cmp = std.mem.order(u8, x.name, y.name);
            if (cmp != .eq) return cmp == .lt;
            // Active (unshadowed) before shadowed, then by source priority.
            if ((x.shadowed_by == null) != (y.shadowed_by == null)) return x.shadowed_by == null;
            return @backingInt(x.source) < @backingInt(y.source);
        }
    }.lt);

    return res;
}

fn scanExplicit(a: Allocator, io: std.Io, workspace: []const u8, res: *DiscoveryResult, catalog: *Catalog, raw: []const u8, kind: Kind) !void {
    const stat = std.Io.Dir.cwd().statFile(io, raw, .{}) catch |err| {
        try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Cannot open explicit {s} {s}: {s}", .{ @tagName(kind), raw, @errorName(err) }));
        return;
    };
    const single = if (stat.kind == .directory and kind == .skill) try std.fs.path.join(a, &.{ raw, "SKILL.md" }) else null;
    defer if (single) |p| a.free(p);
    if (stat.kind == .directory and (single == null or !@import("../../../core/fs.zig").fileExists(io, single.?))) {
        return scanDirectory(a, io, workspace, res, catalog, .explicit, kind, raw, ".", false, null, null);
    }
    const path = try a.dupe(u8, single orelse raw);
    errdefer a.free(path);
    const dir = try a.dupe(u8, std.fs.path.dirname(path) orelse ".");
    errdefer a.free(dir);
    const name = if (kind == .skill and std.mem.eql(u8, std.fs.path.basename(path), "SKILL.md")) std.fs.path.basename(dir) else std.fs.path.stem(path);
    const content = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(MAX_SKILL_BYTES)) catch |err| {
        const parse_error = parseErr(a, "Failed to read Markdown file (limit {d} KiB): {s}", .{ MAX_SKILL_BYTES / 1024, @errorName(err) });
        try catalog.add(.explicit, kind, dir, path, name, parse_error, null, null);
        res.skills.items[res.skills.items.len - 1].directory_backed = stat.kind == .directory;
        return;
    };
    defer a.free(content);
    try catalog.add(.explicit, kind, dir, path, name, parseSkillDocument(a, name, content, .{}), null, null);
    res.skills.items[res.skills.items.len - 1].directory_backed = stat.kind == .directory;
}

fn scanDirectory(
    a: Allocator,
    io: std.Io,
    workspace: []const u8,
    res: *DiscoveryResult,
    catalog: *Catalog,
    source: Source,
    kind: Kind,
    base: []const u8,
    directory: []const u8,
    project: bool,
    plugin_name: ?[]const u8,
    plugin_root: ?[]const u8,
) !void {
    if (if (kind == .skill) catalog.resources.no_skills else catalog.resources.no_templates) return;
    var root = try policy.resolvePath(a, io, base, directory);
    defer root.deinit(a);
    if (project and !root.inside) return;
    var dir = std.Io.Dir.cwd().openDir(io, root.full, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            try res.diagnostics.append(a, try std.fmt.allocPrint(a, "Cannot open {s}: {s}", .{ root.full, @errorName(err) }));
            return;
        },
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if ((source == .user or source == .project) and
            !catalog.settings.enabled(@tagName(source), std.fs.path.basename(directory), entry.name)) continue;
        const flat = kind != .skill;
        if (flat) {
            if (entry.kind != .file and entry.kind != .sym_link) continue;
            if (!std.mem.endsWith(u8, entry.name, ".md")) continue;
        } else if (entry.kind != .directory and entry.kind != .sym_link) continue;
        const default_name = if (flat) std.fs.path.stem(entry.name) else entry.name;
        const skill_dir = if (flat) try a.dupe(u8, root.full) else try std.fs.path.join(a, &.{ root.full, entry.name });
        errdefer a.free(skill_dir);
        const skill_path = try std.fs.path.join(a, &.{ skill_dir, if (flat) entry.name else "SKILL.md" });
        errdefer a.free(skill_path);
        if (project) {
            var resolved = try policy.resolvePath(a, io, workspace, skill_path);
            defer resolved.deinit(a);
            if (!resolved.inside) {
                a.free(skill_dir);
                a.free(skill_path);
                continue;
            }
        }

        const content = std.Io.Dir.cwd().readFileAlloc(io, skill_path, a, .limited(MAX_SKILL_BYTES)) catch |err| {
            if (err == error.FileNotFound or err == error.IsDir) {
                a.free(skill_dir);
                a.free(skill_path);
                continue;
            }
            const parse_error = parseErr(a, "Failed to read Markdown file (limit {d} KiB): {s}", .{ MAX_SKILL_BYTES / 1024, @errorName(err) });
            try catalog.add(source, kind, skill_dir, skill_path, default_name, parse_error, plugin_name, plugin_root);
            continue;
        };
        defer a.free(content);
        try catalog.add(source, kind, skill_dir, skill_path, default_name, parseSkillDocument(a, default_name, content, .{}), plugin_name, plugin_root);
    }
}

const resource_settings = @import("../../../core/resource_settings.zig");
const Catalog = struct {
    settings: resource_settings.Settings,
    a: Allocator,
    io: std.Io,
    home: []const u8,
    records: *std.ArrayList(SkillRecord),
    resources: Resources = .{},
    winners: std.StringHashMapUnmanaged(Source) = .empty,
    user_rules: []const VisibilityRule,
    project_rules: []const VisibilityRule,
    session_rules: []const VisibilityRule,

    /// The record takes ownership of dir and path on success, and of input in all cases.
    fn add(
        self: *Catalog,
        source: Source,
        kind: Kind,
        dir: []u8,
        path: []u8,
        fallback: []const u8,
        input: ParseResult,
        plugin_name: ?[]const u8,
        plugin_root: ?[]const u8,
    ) !void {
        var parsed = input;
        errdefer parsed.deinit(self.a);
        const p_name = if (plugin_name) |pn| try self.a.dupe(u8, pn) else null;
        errdefer if (p_name) |pn| self.a.free(pn);
        try self.records.ensureUnusedCapacity(self.a, 1);
        switch (parsed) {
            .err => |message| {
                const name = try self.a.dupe(u8, fallback);
                self.records.appendAssumeCapacity(.{
                    .name = name,
                    .dir = dir,
                    .path = path,
                    .source = source,
                    .kind = kind,
                    .valid = false,
                    .error_msg = message,
                    .plugin_name = p_name,
                    .description = &.{},
                    .body = &.{},
                });
            },
            .ok => |ok| {
                const vis = resolveVisibility(ok.name, if (kind != .skill and !ok.has_fm_visibility) .manual else ok.fm_visibility, ok.has_fm_visibility, self.user_rules, self.project_rules, self.session_rules);
                const entry = if (source == .user and kind == .skill) try userEntrypoint(self.a, self.io, self.home, dir) else null;
                errdefer if (entry) |ep| self.a.free(ep);
                const body = if (plugin_root) |pr| blk: {
                    const expanded = try plugins.expandPluginRoot(self.a, ok.body, pr);
                    self.a.free(ok.body);
                    break :blk expanded;
                } else ok.body;
                errdefer if (plugin_root != null) self.a.free(body);
                const winner = try self.winners.getOrPut(self.a, ok.name);
                const shadowed = if (winner.found_existing) winner.value_ptr.* else null;
                if (!winner.found_existing) winner.value_ptr.* = source;
                self.records.appendAssumeCapacity(.{
                    .name = ok.name,
                    .source = source,
                    .kind = kind,
                    .dir = dir,
                    .path = path,
                    .entrypoint = entry,
                    .description = ok.description,
                    .argument_hint = ok.argument_hint,
                    .context = ok.context,
                    .body = body,
                    .visibility = vis.value,
                    .visibility_origin = vis.origin,
                    .shadowed_by = shadowed,
                    .plugin_name = p_name,
                    .ignored_fields = ok.ignored_fields,
                });
            },
        }
    }
};

fn userEntrypoint(a: Allocator, io: std.Io, home_dir: []const u8, dir: []const u8) !?[]u8 {
    const path = try std.fs.path.join(a, &.{ dir, "run.py" });
    defer a.free(path);
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    if (st.kind != .file) return null;
    var resolved = try policy.resolvePath(a, io, home_dir, path);
    defer resolved.deinit(a);
    if (!resolved.inside) return null;
    return try a.dupe(u8, resolved.real);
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
    return isInsideActiveDir(a, io, &disc, real_path);
}
pub fn isInsideActiveDir(a: Allocator, io: std.Io, disc: *const DiscoveryResult, real_path: []const u8) bool {
    for (disc.skills.items) |sk| {
        if (!sk.valid or sk.source == .bundled or sk.kind != .skill) continue;
        if (sk.shadowed_by != null and sk.plugin_name == null) continue;
        if (!sk.directory_backed) {
            const real_file = std.Io.Dir.realPathFileAbsoluteAlloc(io, sk.path, a) catch continue;
            defer a.free(real_file);
            if (std.mem.eql(u8, real_file, real_path)) return true;
            continue;
        }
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
    return render(a, .skill, body, raw_args, skill_dir, session_id);
}

pub fn render(a: Allocator, kind: Kind, body: []const u8, raw_args: []const u8, skill_dir: []const u8, session_id: []const u8) ![]u8 {
    const trimmed_args = std.mem.trim(u8, raw_args, " \r\n\t");
    var positional = try splitShellArgs(a, trimmed_args);
    defer {
        for (positional.items) |p| a.free(p);
        positional.deinit(a);
    }

    if (kind == .prompt) return renderPrompt(a, body, positional.items);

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

/// Prime prompt templates number arguments from one, including slice starts.
fn renderPrompt(a: Allocator, body: []const u8, args: []const []u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, body, i, '$')) |start| {
        try out.writer.writeAll(body[i..start]);
        const rest = body[start..];
        var values = args;
        if (std.mem.startsWith(u8, rest, "$ARGUMENTS")) {
            i = start + "$ARGUMENTS".len;
        } else if (std.mem.startsWith(u8, rest, "$@")) {
            i = start + 2;
        } else if (rest.len > 1 and std.ascii.isDigit(rest[1])) {
            var end: usize = 2;
            while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
            const n = std.fmt.parseInt(usize, rest[1..end], 10) catch std.math.maxInt(usize);
            if (n -| 1 < args.len) try out.writer.writeAll(args[n -| 1]);
            i = start + end;
            continue;
        } else if (std.mem.startsWith(u8, rest, "${@:") and std.mem.indexOfScalar(u8, rest, '}') != null) {
            const end = std.mem.indexOfScalar(u8, rest, '}').?;
            var parts = std.mem.splitScalar(u8, rest[4..end], ':');
            const n = std.fmt.parseInt(usize, parts.first(), 10) catch 1;
            values = args[@min(n -| 1, args.len)..];
            if (parts.next()) |raw| {
                const len = std.fmt.parseInt(usize, raw, 10) catch values.len;
                values = values[0..@min(values.len, len)];
            }
            i = start + end + 1;
        } else {
            try out.writer.writeByte('$');
            i = start + 1;
            continue;
        }
        for (values, 0..) |value, n| {
            if (n > 0) try out.writer.writeByte(' ');
            try out.writer.writeAll(value);
        }
    }
    try out.writer.writeAll(body[i..]);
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
        if (sk.entrypoint != null) try full.writer.writeAll(" (Python entry point: skills.run)");
        try full.writer.writeByte('\n');
    }
    if (full.written().len <= MAX_INDEX_BYTES) {
        return .{ .text = try full.toOwnedSlice(), .truncated = false };
    }
    full.deinit();

    // Budget exceeded: degrade to names only, still bounded by the same cap.
    var compact: std.Io.Writer.Allocating = .init(a);
    errdefer compact.deinit();
    try compact.writer.writeAll(INDEX_HEADER);
    var omitted: usize = 0;
    for (visible.items) |sk| {
        const line = try std.fmt.allocPrint(a, "- {s}\n", .{sk.name});
        defer a.free(line);
        if (compact.written().len + line.len + 64 > MAX_INDEX_BYTES) {
            omitted += 1;
            continue;
        }
        try compact.writer.writeAll(line);
    }
    if (omitted > 0) {
        try compact.writer.print("{d} more skills omitted: call `skills.list()`\n", .{omitted});
    } else {
        try compact.writer.writeAll("Descriptions omitted: call `skills.list()`\n");
    }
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
        try o.str("kind", @tagName(sk.kind));
        try o.optStr("entrypoint", sk.entrypoint);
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
        try o.optStr("plugin", sk.plugin_name);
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

pub fn utf8CharCount(s: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + n, s.len);
        count += 1;
    }
    return count;
}

pub fn utf8CharPrefix(s: []const u8, max_chars: usize) []const u8 {
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len and count < max_chars) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const next_i = i + n;
        if (next_i > s.len) break;
        i = next_i;
        count += 1;
    }
    return s[0..i];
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

    // 4. Block scalar is parsed cleanly
    var r4 = parseSkillDocument(a, "block",
        \\---
        \\name: block
        \\description: |
        \\  multiline
        \\---
        \\Body
    , .{});
    defer r4.deinit(a);
    try std.testing.expect(r4 == .ok);
    try std.testing.expectEqualStrings("multiline", r4.ok.description);

    // 5. Nested mapping on ignored field is skipped and recorded
    var r5 = parseSkillDocument(a, "nested",
        \\---
        \\name: nested
        \\hooks:
        \\  pre: cmd
        \\---
        \\Body
    , .{});
    defer r5.deinit(a);
    try std.testing.expect(r5 == .ok);
    try std.testing.expectEqual(@as(usize, 1), r5.ok.ignored_fields.items.len);
    try std.testing.expectEqualStrings("hooks", r5.ok.ignored_fields.items[0]);

    // 6. Over-long description is rejected, never silently truncated
    const long_desc = &@as([1025]u8, @splat('a'));
    const doc6 = try std.fmt.allocPrint(a, "---\nname: long\ndescription: {s}\n---\nBody\n", .{long_desc});
    defer a.free(doc6);
    var r6 = parseSkillDocument(a, "long", doc6, .{});
    defer r6.deinit(a);
    try std.testing.expect(r6 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r6.err, "1024") != null);
}

test "parseSkillDocument supports block scalars, nested metadata, flow collections, comments, and UTF-8 char limits" {
    const a = std.testing.allocator;

    // 1. Folded block scalar (>-) with multiple lines, paragraph break, and trailing nested metadata
    var r1 = parseSkillDocument(a, "egm-brainstorm",
        \\---
        \\name: egm-brainstorm
        \\license: Apache-2.0
        \\disable-model-invocation: true # manual only
        \\description: >-
        \\  Interactive ideation and brainstorming skill.
        \\  Helps turn concepts into hypotheses.
        \\
        \\  Produces an RFC summary.
        \\metadata:
        \\  logo: assets/icon.svg
        \\  nested:
        \\    name: inner-should-not-override
        \\    description: inner-desc-should-not-override
        \\---
        \\Body
    , .{});
    defer r1.deinit(a);
    try std.testing.expect(r1 == .ok);
    try std.testing.expectEqualStrings("egm-brainstorm", r1.ok.name);
    try std.testing.expectEqual(Visibility.manual, r1.ok.fm_visibility);
    try std.testing.expectEqualStrings(
        "Interactive ideation and brainstorming skill. Helps turn concepts into hypotheses.\nProduces an RFC summary.",
        r1.ok.description,
    );

    // 2. Literal block scalar (|) and explicit indent + chomp (>2-)
    var r2 = parseSkillDocument(a, "lit",
        \\---
        \\name: lit
        \\description: |+
        \\  line one
        \\  line two
        \\argument-hint: >2-
        \\  [arg1]
        \\  [arg2]
        \\---
        \\Body
    , .{});
    defer r2.deinit(a);
    try std.testing.expect(r2 == .ok);
    try std.testing.expectEqualStrings("line one\nline two", r2.ok.description);
    try std.testing.expectEqualStrings("[arg1] [arg2]", r2.ok.argument_hint.?);

    // 3. Column-0 YAML sequence under ignored/unknown keys and allowed-tools list
    var r3 = parseSkillDocument(a, "turnstile",
        \\---
        \\name: turnstile
        \\description: Turnstile setup
        \\allowed-tools:
        \\- Bash
        \\- Read
        \\references:
        \\- vanilla-html
        \\- nextjs-app
        \\---
        \\Body
    , .{});
    defer r3.deinit(a);
    try std.testing.expect(r3 == .ok);
    try std.testing.expectEqual(@as(usize, 1), r3.ok.ignored_fields.items.len);
    try std.testing.expectEqualStrings("allowed-tools", r3.ok.ignored_fields.items[0]);

    // 4. Nested flow mapping and multi-line flow collection
    var r4 = parseSkillDocument(a, "hot-list",
        \\---
        \\name: hot-list
        \\version: 1.0.2 # release version
        \\description: Hot list
        \\metadata: {"openclaw":{"emoji":"🔥","requires":{"bins":["python3"]}}}
        \\tags: [
        \\  "one",
        \\  "two"
        \\]
        \\---
        \\Body
    , .{});
    defer r4.deinit(a);
    try std.testing.expect(r4 == .ok);
    try std.testing.expectEqualStrings("Hot list", r4.ok.description);

    // 5. Plain multiline scalar continuation + URL with # preserved
    var r5 = parseSkillDocument(a, "cont",
        \\---
        \\name: cont
        \\homepage: https://example.com/docs#section # keep url hash
        \\description: First line
        \\  second line
        \\---
        \\Body
    , .{});
    defer r5.deinit(a);
    try std.testing.expect(r5 == .ok);
    try std.testing.expectEqualStrings("First line second line", r5.ok.description);

    // 6. UTF-8 character limit: 400 CJK chars (1200 bytes) succeeds; 1025 CJK chars fails
    var ok_buf: std.Io.Writer.Allocating = .init(a);
    defer ok_buf.deinit();
    try ok_buf.writer.writeAll("---\nname: cjk-ok\ndescription: ");
    for (0..400) |_| try ok_buf.writer.writeAll("中");
    try ok_buf.writer.writeAll("\n---\nBody\n");
    var r6 = parseSkillDocument(a, "cjk-ok", ok_buf.written(), .{});
    defer r6.deinit(a);
    try std.testing.expect(r6 == .ok);
    try std.testing.expectEqual(@as(usize, 400), utf8CharCount(r6.ok.description));

    var bad_buf: std.Io.Writer.Allocating = .init(a);
    defer bad_buf.deinit();
    try bad_buf.writer.writeAll("---\nname: cjk-bad\ndescription: ");
    for (0..1025) |_| try bad_buf.writer.writeAll("中");
    try bad_buf.writer.writeAll("\n---\nBody\n");
    var r7 = parseSkillDocument(a, "cjk-bad", bad_buf.written(), .{});
    defer r7.deinit(a);
    try std.testing.expect(r7 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r7.err, "1024") != null);

    // 7. Invalid cases still rejected with line numbers
    var r8 = parseSkillDocument(a, "bad-flow",
        \\---
        \\name: bad-flow
        \\description: ok
        \\metadata: {"a": [1, 2}
        \\---
        \\Body
    , .{});
    defer r8.deinit(a);
    try std.testing.expect(r8 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r8.err, "Line 4") != null);

    var r9 = parseSkillDocument(a, "bad-desc-nested",
        \\---
        \\name: bad-desc-nested
        \\description:
        \\  nested: nope
        \\---
        \\Body
    , .{});
    defer r9.deinit(a);
    try std.testing.expect(r9 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r9.err, "Line 4") != null);

    var r10 = parseSkillDocument(a, "bad-indent",
        \\---
        \\  orphan: indent
        \\---
        \\Body
    , .{});
    defer r10.deinit(a);
    try std.testing.expect(r10 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r10.err, "Line 2") != null);

    var r11 = parseSkillDocument(a, "bad-list",
        \\---
        \\- top-level-item
        \\---
        \\Body
    , .{});
    defer r11.deinit(a);
    try std.testing.expect(r11 == .err);
    try std.testing.expect(std.mem.indexOf(u8, r11.err, "Line 2") != null);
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
    try std.testing.expectEqual(resource_settings.bundled.len + 3, disc.skills.items.len);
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
    const desc_250 = &@as([250]u8, @splat('d'));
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

test "Prime templates keep quoted arguments, one-based slices and literal argument values" {
    const a = std.testing.allocator;
    const rendered = try render(a, .prompt, "$1|$2|$4|$@|$ARGUMENTS|${@:2:1}|${@:9}|$HOME", "\"two words\" '$1' end", "", "");
    defer a.free(rendered);
    try std.testing.expectEqualStrings("two words|$1||two words $1 end|two words $1 end|$1||$HOME", rendered);
}

test "flat commands share visibility and shadowing but never authorize their whole directory for reads" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "ws/.claude/commands", "ws/.pylon/prompts", "home/prompts" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.claude/commands/greet.md", .data = "Hello $0" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/prompts/greet.md", .data = "Hello $1" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/prompts/ask.md", .data = "Question: $1" });
    const ws = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", a);
    defer a.free(home);
    var disc = try discover(a, io, ws, home, null, &.{});
    defer disc.deinit(a);
    try std.testing.expectEqual(resource_settings.bundled.len + 3, disc.skills.items.len);
    try std.testing.expectEqual(Kind.prompt, disc.findActive("greet").?.kind);
    try std.testing.expectEqual(Visibility.manual, disc.findActive("ask").?.visibility);
    try std.testing.expect(!isInsideDiscoveredSkillDir(a, io, ws, home, null, disc.findActive("ask").?.dir));
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/settings.json", .data = "{\"skills\":{\"claude_compat\":false}}" });
    var refreshed = try discover(a, io, ws, home, null, &.{});
    defer refreshed.deinit(a);
    try std.testing.expectEqual(resource_settings.bundled.len + 2, refreshed.skills.items.len);
}

test "bundled Markdown skills are usable without files and yield to local overrides" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws/.pylon/skills/skill-creator");
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/skills/skill-creator/SKILL.md", .data = "Author using our conventions." });
    const ws = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", a);
    defer a.free(home);
    const rules = [_]VisibilityRule{.{ .pattern = @constCast("review-evidence"), .value = .manual }};
    var disc = try discover(a, io, ws, home, null, &rules);
    defer disc.deinit(a);
    for (resource_settings.bundled) |name| {
        const item = disc.findActive(name) orelse return error.MissingBundledSkill;
        try std.testing.expect(item.valid);
        try std.testing.expect(item.description.len > 0);
    }
    const local = disc.findActive("skill-creator").?;
    try std.testing.expectEqual(Source.project, local.source);
    const review = disc.findActive("review-evidence").?;
    try std.testing.expectEqual(Source.bundled, review.source);
    try std.testing.expect(review.valid and review.body.len > 0 and review.entrypoint == null);
    try std.testing.expectEqual(Visibility.manual, review.visibility);
    try std.testing.expect(!isInsideDiscoveredSkillDir(a, io, ws, home, null, review.dir));
}

test "discover loads enabled plugin skills and commands and supports plugin:skill lookup" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{
        "ws/.pylon/skills/review",
        "ws/.pylon/plugins/installed/kit/.claude-plugin",
        "ws/.pylon/plugins/installed/kit/skills/review",
        "ws/.pylon/plugins/installed/kit/commands",
        "home",
    }) |dir| try tmp.dir.createDirPath(io, dir);

    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/skills/review/SKILL.md", .data = "---\nname: review\ndescription: Project review\n---\nProj body\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/plugins/installed/kit/.claude-plugin/plugin.json", .data = "{\"name\":\"kit\",\"version\":\"1.0.0\"}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/plugins/installed/kit/skills/review/SKILL.md", .data = "---\nname: review\ndescription: Plugin review\n---\nRoot ${CLAUDE_PLUGIN_ROOT}/x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/plugins/installed/kit/commands/ping.md", .data = "Ping $0" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ws/.pylon/plugins/registry.json", .data = "{\"plugins\":[{\"name\":\"kit\",\"version\":\"1.0.0\",\"enabled\":true}]}" });

    const ws = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", a);
    defer a.free(home);

    var disc = try discover(a, io, ws, home, null, &.{});
    defer disc.deinit(a);

    const active = disc.findActive("review").?;
    try std.testing.expectEqual(Source.project, active.source);
    const plug_sk = disc.findActive("kit:review").?;
    try std.testing.expectEqual(Source.plugin_project, plug_sk.source);
    try std.testing.expect(std.mem.indexOf(u8, plug_sk.body, "/plugins/installed/kit/x") != null);
    try std.testing.expect(isInsideDiscoveredSkillDir(a, io, ws, home, null, plug_sk.dir));

    const cmd_sk = disc.findActive("kit:ping").?;
    try std.testing.expectEqual(Kind.command, cmd_sk.kind);
    try std.testing.expectEqualStrings("kit", cmd_sk.plugin_name.?);

    _ = try plugins.setEnabled(a, io, ws, home, "kit", .project, false);
    var disc2 = try discover(a, io, ws, home, null, &.{});
    defer disc2.deinit(a);
    try std.testing.expect(disc2.findActive("kit:review") == null);
    try std.testing.expect(disc2.findActive("kit:ping") == null);
}

test "single-file explicit skill never authorizes sibling files and missing/oversize explicit skills do not abort discovery" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ws");
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "outside/dir-skill");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/flat.md", .data = "---\nname: flat-skill\ndescription: Single file\n---\nBody\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "host secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/dir-skill/SKILL.md", .data = "---\nname: dir-skill\ndescription: Dir skill\n---\nBody\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/dir-skill/helper.txt", .data = "ok helper" });
    const huge = try a.alloc(u8, MAX_SKILL_BYTES + 128);
    defer a.free(huge);
    @memset(huge, 'x');
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/huge.md", .data = huge });

    const ws = try tmp.dir.realPathFileAlloc(io, "ws", a);
    defer a.free(ws);
    const home = try tmp.dir.realPathFileAlloc(io, "home", a);
    defer a.free(home);
    const flat = try tmp.dir.realPathFileAlloc(io, "outside/flat.md", a);
    defer a.free(flat);
    const secret = try tmp.dir.realPathFileAlloc(io, "outside/secret.txt", a);
    defer a.free(secret);
    const dir_skill = try tmp.dir.realPathFileAlloc(io, "outside/dir-skill", a);
    defer a.free(dir_skill);
    const helper = try tmp.dir.realPathFileAlloc(io, "outside/dir-skill/helper.txt", a);
    defer a.free(helper);
    const huge_path = try tmp.dir.realPathFileAlloc(io, "outside/huge.md", a);
    defer a.free(huge_path);
    const missing = try std.fs.path.join(a, &.{ home, "does-not-exist.md" });
    defer a.free(missing);

    const explicit = [_][]const u8{ flat, dir_skill, missing, huge_path };
    var disc = try discoverConfigured(a, io, ws, home, null, &.{}, .{ .skills = &explicit });
    defer disc.deinit(a);

    try std.testing.expect(disc.findActive("flat-skill") != null);
    try std.testing.expect(disc.findActive("dir-skill") != null);
    try std.testing.expect(disc.diagnostics.items.len > 0);
    // Flat explicit skill authorizes only itself, never sibling files in its parent directory.
    try std.testing.expect(isInsideActiveDir(a, io, &disc, flat));
    try std.testing.expect(!isInsideActiveDir(a, io, &disc, secret));
    // Directory-backed explicit skill authorizes files inside its dedicated skill directory.
    try std.testing.expect(isInsideActiveDir(a, io, &disc, helper));
}

pub fn freeVisibilityRules(a: Allocator, rules: []VisibilityRule) void {
    for (rules) |*r| {
        var rr = r.*;
        rr.deinit(a);
    }
    a.free(rules);
}
