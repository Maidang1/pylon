const std = @import("std");

/// Glob matching on '/'-separated paths: `**` spans directories, `*` and `?`
/// stay within one path segment.
pub fn globMatch(pat: []const u8, str: []const u8) bool {
    if (pat.len == 0) return str.len == 0;
    if (std.mem.startsWith(u8, pat, "**")) {
        var rest = pat[2..];
        if (rest.len > 0 and rest[0] == '/') rest = rest[1..];
        if (globMatch(rest, str)) return true;
        var i: usize = 0;
        while (i < str.len) : (i += 1) {
            if (str[i] == '/' and globMatch(rest, str[i + 1 ..])) return true;
        }
        return rest.len == 0;
    }
    switch (pat[0]) {
        '*' => {
            var i: usize = 0;
            while (true) : (i += 1) {
                if (globMatch(pat[1..], str[i..])) return true;
                if (i >= str.len or str[i] == '/') return false;
            }
        },
        '?' => return str.len > 0 and str[0] != '/' and globMatch(pat[1..], str[1..]),
        else => return str.len > 0 and str[0] == pat[0] and globMatch(pat[1..], str[1..]),
    }
}
