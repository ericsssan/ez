const std = @import("std");

/// Simple glob matcher supporting `*`, `**`, and `?`.
///
/// `*`  matches zero or more characters except '/'.
/// `**` matches zero or more characters including '/'.
/// `?`  matches exactly one character except '/'.
///
/// This is intentionally a minimal implementation sufficient for the
/// include and exclude patterns of a config.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    return globMatchInner(pattern, text, 0);
}

fn globMatchInner(pattern: []const u8, text: []const u8, depth: u32) bool {
    // Guard against runaway recursion on pathological patterns.
    if (depth > 64) return false;

    var pi: usize = 0;
    var ti: usize = 0;

    while (pi < pattern.len) {
        if (pi + 1 < pattern.len and pattern[pi] == '*' and pattern[pi + 1] == '*') {
            // '**' — matches everything including '/'.
            // Skip any trailing '/' after '**' in the pattern (e.g. `**/`).
            var rest = pi + 2;
            if (rest < pattern.len and pattern[rest] == '/') rest += 1;

            // Try matching the remainder of the pattern at every position.
            var k = ti;
            while (k <= text.len) : (k += 1) {
                if (globMatchInner(pattern[rest..], text[k..], depth + 1)) return true;
            }
            return false;
        } else if (pattern[pi] == '*') {
            // '*' — matches everything except '/'.
            const rest = pi + 1;
            var k = ti;
            while (k <= text.len) : (k += 1) {
                if (k > ti and text[k - 1] == '/') break; // stop at '/'
                if (globMatchInner(pattern[rest..], text[k..], depth + 1)) return true;
            }
            return false;
        } else if (pattern[pi] == '?') {
            if (ti >= text.len or text[ti] == '/') return false;
            pi += 1;
            ti += 1;
        } else {
            if (ti >= text.len) return false;
            if (pattern[pi] != text[ti]) return false;
            pi += 1;
            ti += 1;
        }
    }
    return ti == text.len;
}

// ── Tests ──────────────────────────────────────────────────────────

test "globMatch basics" {
    const expect = std.testing.expect;

    // Literal
    try expect(globMatch("foo", "foo"));
    try expect(!globMatch("foo", "bar"));

    // Single star
    try expect(globMatch("*.js", "index.js"));
    try expect(!globMatch("*.js", "src/index.js"));

    // Double star
    try expect(globMatch("**/*.js", "src/index.js"));
    try expect(globMatch("**/*.js", "index.js"));

    // Question mark
    try expect(globMatch("?.js", "a.js"));
    try expect(!globMatch("?.js", "ab.js"));
}
