//! Implicit extraction uses a closed vocabulary. Only an explicit request to
//! remember a project note may contribute free text, checked again at storage.
const std = @import("std");
const String = []const u8;

const commands = [_]String{
    "bun run build:zig", "bun run test:zig", "bun run test:py", "bun run typecheck",
    "bun run build",     "bun test",         "pnpm test",       "pnpm build",
    "npm test",          "npm run build",    "yarn test",       "zig build test",
    "zig build",         "cargo test",       "cargo check",     "go test ./...",
    "python -m pytest",  "pytest",           "uv run pytest",   "make test",
    "make check",        "mix test",
};
const tools = [_]String{ "bun", "pnpm", "npm", "yarn", "uv", "ruff", "prettier", "TypeScript", "Python 3.12", "Zig 0.17.1" };
const preferences = [_]String{ "concise answers", "short answers", "detailed explanations", "Chinese", "English", "中文", "英文", "简洁回答" };

fn clean(text: String) String {
    const trimmed = std.mem.trim(u8, text, " \r\n\t`*!");
    const end = if (std.mem.endsWith(u8, trimmed, "。"))
        trimmed.len - "。".len
    else if (std.mem.endsWith(u8, trimmed, ".") and !std.mem.endsWith(u8, trimmed, "..."))
        trimmed.len - 1
    else
        trimmed.len;
    return std.mem.trimEnd(u8, trimmed[0..end], " `*");
}

fn statement(prompt: String) String {
    const line = clean(prompt);
    return after(line, &.{ "Remember: ", "Remember that ", "Please remember that ", "请记住，" }) orelse line;
}

fn after(line: String, prefixes: []const String) ?String {
    for (prefixes) |prefix| if (std.ascii.startsWithIgnoreCase(line, prefix)) return clean(line[prefix.len..]);
    return null;
}

fn recognized(value: String, options: []const String) ?String {
    for (options) |option| if (std.ascii.eqlIgnoreCase(value, option)) return option;
    return null;
}

pub fn preference(prompt: String) ?String {
    // Personal scope may cross project boundaries. Never infer a preference
    // from an assistant response or from a workspace-specific request.
    const value = after(statement(prompt), &.{ "I prefer using ", "I prefer ", "Always reply in ", "Please always respond in ", "我更喜欢", "我偏好", "以后请用" }) orelse return null;
    return recognized(value, &preferences) orelse recognized(value, &tools);
}

pub fn verifiedGate(command: String) ?String {
    const trimmed = std.mem.trim(u8, command, " \t");
    for (commands) |known| if (std.mem.eql(u8, trimmed, known)) return known;
    return null;
}

pub fn projectNote(prompt: String) ?String {
    const note = after(std.mem.trim(u8, prompt, " \t"), &.{
        "Remember for this project: ", "Remember this project rule: ",
        "记住项目约定：",
        "请记住项目约定：",
        "请记住这个项目的约定：",
    }) orelse return null;
    if (note.len == 0 or note.len > 350) return null;
    for (note) |c| if (std.ascii.isControl(c)) return null;
    return note;
}

pub fn convention(prompt: String) ?String {
    const line = statement(prompt);
    const value = after(line, &.{ "This project uses ", "In this project use ", "In this project, use ", "For this project, use ", "This repo uses ", "We use ", "Project convention: ", "本项目使用", "这个项目使用" }) orelse blk: {
        const rest = after(line, &.{ "Use ", "Always use " }) orelse return null;
        for ([_]String{ " for this project", " in this project", " in this repo", " for tests", " for testing" }) |suffix| {
            if (std.ascii.endsWithIgnoreCase(rest, suffix)) break :blk clean(rest[0 .. rest.len - suffix.len]);
        }
        return null;
    };
    return recognized(value, &commands) orelse recognized(value, &tools);
}

pub fn reportedCheck(answer: String) ?String {
    var lines = std.mem.tokenizeScalar(u8, answer, '\n');
    while (lines.next()) |raw| {
        const line = clean(std.mem.trimStart(u8, raw, "- \t"));
        if (after(line, &.{ "Tests passed: ", "Passed: ", "Checks passed: ", "Successfully ran ", "验证通过：", "测试通过：" })) |value| {
            if (recognized(value, &commands)) |command| return command;
        }
        for ([_]String{ " passed", " succeeded", " 通过", " 已通过" }) |suffix| {
            if (!std.ascii.endsWithIgnoreCase(line, suffix)) continue;
            if (recognized(clean(line[0 .. line.len - suffix.len]), &commands)) |command| return command;
        }
    }
    return null;
}

test "project memory extraction accepts durable hints without copying arbitrary strings" {
    const t = std.testing;
    try t.expectEqualStrings("pnpm", convention("This project uses `pnpm`.").?);
    try t.expectEqualStrings("bun", convention("Remember that this project uses bun.").?);
    try t.expectEqualStrings("go test ./...", reportedCheck("`go test ./...` passed.").?);
    try t.expectEqualStrings("bun test", convention("Use bun test for tests").?);
    try t.expectEqualStrings("中文", preference("我偏好中文。").?);
    try t.expectEqualStrings("concise answers", preference("I prefer concise answers.").?);
    try t.expectEqualStrings("bun run test:zig", reportedCheck("Done.\n- `bun run test:zig` passed.").?);
    try t.expect(preference("I prefer API_KEY=a-secret") == null);
    try t.expect(preference("This project uses pnpm") == null);
    try t.expectEqualStrings("页面使用 CSS Modules", projectNote("请记住项目约定：页面使用 CSS Modules。").?);
    try t.expect(projectNote("Remember for this project: one\ntwo") == null);
    try t.expect(verifiedGate("bun test && echo private") == null);
    try t.expect(convention("We use bun test --token untrusted") == null);
    try t.expect(reportedCheck("bun test failed") == null);
    try t.expect(reportedCheck("Passed: echo my-private-data") == null);
}
