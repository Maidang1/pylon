//! Lexical colors for fenced examples and Python cells. Text is always kept verbatim.
const std = @import("std");
const ot = @import("opentui");
const Colors = @import("theme.zig").Colors;

pub const Language = enum { zig, python, javascript, json, shell, plain };
pub fn language(info: []const u8) Language {
    const end = std.mem.findAny(u8, info, &std.ascii.whitespace) orelse info.len;
    const names = std.StaticStringMap(Language).initComptime(.{
        .{ "zig", .zig },               .{ "python", .python },  .{ "py", .python },             .{ "python3", .python },
        .{ "javascript", .javascript }, .{ "js", .javascript },  .{ "typescript", .javascript }, .{ "ts", .javascript },
        .{ "jsx", .javascript },        .{ "tsx", .javascript }, .{ "json", .json },             .{ "bash", .shell },
        .{ "sh", .shell },              .{ "shell", .shell },    .{ "zsh", .shell },
    });
    return names.get(info[0..end]) orelse .plain;
}
const Kind = enum { text, comment, string, number, keyword };
const Token = struct { end: usize, kind: Kind = .text };
fn keyword(lang: Language, word: []const u8) bool {
    const words = switch (lang) {
        .zig => "addrspace align allowzero and anyframe anytype asm async await break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable usingnamespace var volatile while true false null undefined",
        .python => "False None True and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield match case",
        .javascript => "abstract as async await break case catch class const constructor continue declare default delete do else enum export extends false finally for from function if implements import in instanceof interface let new null of private protected public readonly return static super switch this throw true try type typeof undefined var void while yield",
        .json => "true false null",
        .shell => "case do done elif else esac export fi for function if in local readonly return select then until while",
        .plain => return false,
    };
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |candidate| if (std.mem.eql(u8, word, candidate)) return true;
    return false;
}
pub fn token(lang: Language, code: []const u8, i: usize) Token {
    const rest = code[i..];
    const c = rest[0];
    const slash_comments = lang == .zig or lang == .javascript;
    const hash_comment = (lang == .python or lang == .shell) and c == '#';
    if (hash_comment or (slash_comments and std.mem.startsWith(u8, rest, "//"))) return .{ .end = i + (std.mem.findScalar(u8, rest, '\n') orelse rest.len), .kind = .comment };
    if (lang == .javascript and std.mem.startsWith(u8, rest, "/*")) return .{ .end = if (std.mem.find(u8, rest[2..], "*/")) |n| i + n + 4 else code.len, .kind = .comment };
    if (c == '"' or (lang != .json and c == '\'') or (lang == .javascript and c == '`')) {
        const triple = lang == .python and rest.len >= 3 and rest[1] == c and rest[2] == c;
        const quote_len: usize = if (triple) 3 else 1;
        var end = i + quote_len;
        while (end < code.len) {
            if (code[end] == '\\') {
                end = @min(code.len, end + 2);
            } else if (std.mem.startsWith(u8, code[end..], rest[0..quote_len])) {
                end += quote_len;
                break;
            } else end += 1;
        }
        return .{ .end = end, .kind = .string };
    }
    if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) {
        var end = i + 1;
        while (end < code.len and (std.ascii.isAlphanumeric(code[end]) or code[end] == '_' or code[end] >= 0x80)) end += 1;
        return .{ .end = end, .kind = if (std.ascii.isDigit(c)) .number else if (keyword(lang, code[i..end])) .keyword else .text };
    }
    return .{ .end = i + 1 };
}
pub fn append(a: std.mem.Allocator, chunks: *std.ArrayList(ot.context.StyledTextChunk), code: []const u8, lang: Language, colors: *const Colors) !void {
    try appendBg(a, chunks, code, lang, colors, colors.code_bg);
}

pub fn appendBg(a: std.mem.Allocator, chunks: *std.ArrayList(ot.context.StyledTextChunk), code: []const u8, lang: Language, colors: *const Colors, bg: ?ot.RGBA) !void {
    var i: usize = 0;
    while (i < code.len) {
        const first = if (lang == .plain) Token{ .end = code.len } else token(lang, code, i);
        var end = first.end;
        while (end < code.len) {
            const next = token(lang, code, end);
            if (next.kind != first.kind) break;
            end = next.end;
        }
        try chunks.append(a, .{ .byte_count = @intCast(end - i), .foreground = switch (first.kind) {
            .text => colors.code_text,
            .keyword => colors.purple,
            .string => colors.green,
            .number => colors.amber,
            .comment => colors.code_comment,
        }, .background = bg, .attributes = switch (first.kind) {
            .keyword => ot.TextAttributes.BOLD,
            .comment => ot.TextAttributes.ITALIC,
            else => 0,
        } });
        i = end;
    }
}
