const std = @import("std");

// ── Types ────────────────────────────────────────────────────

pub const Severity = enum { off, warn, @"error" };

pub const DisableDirective = struct {
    kind: Kind,
    rule_name: ?[]const u8, // null means "all rules"
    /// First byte offset the directive applies to.
    from: u32,
    /// Last byte offset a `lines` directive applies to.
    to: u32 = 0,
    /// The severity an `eslint rule: severity` comment sets.
    severity: Severity = .off,

    pub const Kind = enum {
        ez_disable, // ez-disable — from the start of its line onward
        ez_enable,
        eslint_disable, // /* eslint-disable */ — from the comment onward
        eslint_enable,
        lines, // the one line named by a *-next-line or eslint-disable-line comment
        config, // /* eslint rule: off */ — the whole file
    };
};

pub const InlineDisables = struct {
    directives: []const DisableDirective,
    allocator: std.mem.Allocator,
    owned: bool = true,

    const State = enum {
        normal,
        line_comment,
        block_comment,
        string,
        template,
    };

    /// Return an InlineDisables with no directives (for error fallback).
    pub fn empty() InlineDisables {
        return .{
            .directives = &.{},
            .allocator = undefined,
            .owned = false,
        };
    }

    /// Scan source for comment directives. Returns the struct.
    pub fn parse(allocator: std.mem.Allocator, source: []const u8) !InlineDisables {
        var directives: std.ArrayList(DisableDirective) = .empty;
        errdefer directives.deinit(allocator);

        var state: State = .normal;
        var comment_start: usize = 0;
        var quote_char: u8 = 0;
        var i: usize = 0;

        while (i < source.len) {
            const c = source[i];

            switch (state) {
                .normal => {
                    if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
                        state = .line_comment;
                        comment_start = i;
                        i += 2;
                    } else if (c == '/' and i + 1 < source.len and source[i + 1] == '*') {
                        state = .block_comment;
                        comment_start = i;
                        i += 2;
                    } else if (c == '\'' or c == '"') {
                        state = .string;
                        quote_char = c;
                        i += 1;
                    } else if (c == '`') {
                        state = .template;
                        i += 1;
                    } else {
                        i += 1;
                    }
                },
                .line_comment => {
                    const end = nextTerminator(source, i);
                    try addComment(allocator, &directives, source, comment_start, end, false);
                    i = end;
                    state = .normal;
                },
                .block_comment => {
                    if (c == '*' and i + 1 < source.len and source[i + 1] == '/') {
                        i += 2;
                        try addComment(allocator, &directives, source, comment_start, i, true);
                        state = .normal;
                    } else {
                        i += 1;
                    }
                },
                .string => {
                    if (c == '\\' and i + 1 < source.len) {
                        i += 2; // skip escaped char
                    } else if (c == quote_char or c == '\n') {
                        // A newline means an unterminated string — bail back to normal
                        state = .normal;
                        i += 1;
                    } else {
                        i += 1;
                    }
                },
                .template => {
                    if (c == '\\' and i + 1 < source.len) {
                        i += 2; // skip escaped char
                    } else if (c == '`') {
                        state = .normal;
                        i += 1;
                    } else {
                        i += 1;
                    }
                },
            }
        }

        // `//` with nothing after it at EOF never reaches the line_comment arm.
        return .{
            .directives = try directives.toOwnedSlice(allocator),
            .allocator = allocator,
        };
    }

    /// Free the directives slice.
    pub fn deinit(self: *InlineDisables) void {
        if (self.owned and self.directives.len > 0) {
            self.allocator.free(self.directives);
        }
        self.* = undefined;
    }

    /// Parse directives from a pre-tokenized comment list.  Avoids the full
    /// source state-machine scan done by `parse`: the lexer already
    /// identified every comment while tokenizing, so we iterate that array.
    ///
    /// `comment_kinds[i]` is 0 for line comments (`//`) and 1 for block
    /// comments (`/* */`).  `comment_starts[i]` points to the leading `/`.
    /// `comment_ends[i]` is one past the end: for line comments, before the
    /// trailing newline; for block comments, after `*/`.
    pub fn parseFromComments(
        allocator: std.mem.Allocator,
        source: []const u8,
        comment_starts: []const u32,
        comment_ends: []const u32,
        comment_kinds: []const u8,
    ) !InlineDisables {
        var directives: std.ArrayList(DisableDirective) = .empty;
        errdefer directives.deinit(allocator);

        const n = @min(@min(comment_starts.len, comment_ends.len), comment_kinds.len);
        for (comment_starts[0..n], comment_ends[0..n], comment_kinds[0..n]) |c_start, c_end, kind| {
            // Bail if bounds look corrupt, and skip `#!` and HTML-like comments.
            if (c_start + 2 > c_end or c_end > source.len or source[c_start] != '/') continue;
            try addComment(allocator, &directives, source, c_start, c_end, kind == 1);
        }

        return .{
            .directives = try directives.toOwnedSlice(allocator),
            .allocator = allocator,
        };
    }

    /// Whether a diagnostic starting at byte `offset` for `rule_name` is suppressed.
    pub fn isSuppressed(self: *const InlineDisables, offset: u32, rule_name: []const u8) bool {
        // The ez and ESLint ranges are separate: `ez-enable` does not undo
        // `eslint-disable`, nor the other way round.
        var ez = false;
        var eslint = false;
        var lines = false;
        for (self.directives) |d| {
            if (d.kind == .config or d.from > offset) continue;
            if (d.rule_name) |id| if (!matchesRule(id, rule_name)) continue;

            switch (d.kind) {
                .ez_disable => ez = true,
                .ez_enable => ez = false,
                .eslint_disable => eslint = true,
                .eslint_enable => eslint = false,
                .lines => lines = lines or offset <= d.to,
                .config => unreachable,
            }
        }
        if (ez or eslint or lines) return true;
        return self.configuredSeverity(rule_name) == .off;
    }

    /// The severity set for `rule_name` by an `eslint` comment. As in ESLint,
    /// only the first comment that configures a rule counts.
    pub fn configuredSeverity(self: *const InlineDisables, rule_name: []const u8) ?Severity {
        for (self.directives) |d| {
            if (d.kind == .config and matchesRule(d.rule_name.?, rule_name)) return d.severity;
        }
        return null;
    }
};

// ── Rule ids ─────────────────────────────────────────────────

/// Native rules are named without their plugin; comments name them with it.
const plugin_rules = std.StaticStringMap([]const u8).initComptime(blk: {
    @setEvalBranchQuota(10_000);
    const typescript = [_][]const u8{
        "adjacent-overload-signatures",
        "array-type",
        "await-thenable",
        "ban-ts-comment",
        "ban-tslint-comment",
        "class-literal-property-style",
        "consistent-generic-constructors",
        "consistent-indexed-object-style",
        "consistent-type-assertions",
        "consistent-type-definitions",
        "consistent-type-imports",
        "default-param-last",
        "dot-notation",
        "init-declarations",
        "max-params",
        "method-signature-style",
        "no-array-constructor",
        "no-array-delete",
        "no-base-to-string",
        "no-confusing-non-null-assertion",
        "no-confusing-void-expression",
        "no-dupe-class-members",
        "no-duplicate-enum-values",
        "no-duplicate-type-constituents",
        "no-dynamic-delete",
        "no-empty-function",
        "no-empty-interface",
        "no-empty-object-type",
        "no-explicit-any",
        "no-extra-non-null-assertion",
        "no-extraneous-class",
        "no-floating-promises",
        "no-for-in-array",
        "no-implied-eval",
        "no-import-type-side-effects",
        "no-inferrable-types",
        "no-invalid-void-type",
        "no-loop-func",
        "no-loss-of-precision",
        "no-meaningless-void-operator",
        "no-misused-new",
        "no-misused-promises",
        "no-mixed-enums",
        "no-namespace",
        "no-non-null-asserted-nullish-coalescing",
        "no-non-null-asserted-optional-chain",
        "no-non-null-assertion",
        "no-redeclare",
        "no-redundant-type-constituents",
        "no-require-imports",
        "no-restricted-types",
        "no-shadow",
        "no-this-alias",
        "no-unnecessary-boolean-literal-compare",
        "no-unnecessary-condition",
        "no-unnecessary-parameter-property-assignment",
        "no-unnecessary-qualifier",
        "no-unnecessary-template-expression",
        "no-unnecessary-type-arguments",
        "no-unnecessary-type-constraint",
        "no-unnecessary-type-conversion",
        "no-unnecessary-type-parameters",
        "no-unsafe-argument",
        "no-unsafe-assignment",
        "no-unsafe-call",
        "no-unsafe-declaration-merging",
        "no-unsafe-enum-comparison",
        "no-unsafe-function-type",
        "no-unsafe-member-access",
        "no-unsafe-return",
        "no-unsafe-type-assertion",
        "no-unsafe-unary-minus",
        "no-unused-private-class-members",
        "no-use-before-define",
        "no-useless-constructor",
        "no-useless-empty-export",
        "no-var-requires",
        "no-wrapper-object-types",
        "non-nullable-type-assertion-style",
        "only-throw-error",
        "parameter-properties",
        "prefer-as-const",
        "prefer-enum-initializers",
        "prefer-find",
        "prefer-for-of",
        "prefer-function-type",
        "prefer-includes",
        "prefer-literal-enum-member",
        "prefer-namespace-keyword",
        "prefer-nullish-coalescing",
        "prefer-optional-chain",
        "prefer-promise-reject-errors",
        "prefer-readonly",
        "prefer-readonly-parameter-types",
        "prefer-reduce-type-parameter",
        "prefer-regexp-exec",
        "prefer-return-this-type",
        "prefer-string-starts-ends-with",
        "prefer-ts-expect-error",
        "promise-function-async",
        "related-getter-setter-pairs",
        "require-array-sort-compare",
        "require-await",
        "restrict-plus-operands",
        "restrict-template-expressions",
        "return-await",
        "sort-type-constituents",
        "strict-boolean-expressions",
        "switch-exhaustiveness-check",
        "triple-slash-reference",
        "unbound-method",
        "use-unknown-in-catch-callback-variable",
    };
    const unicorn = [_][]const u8{
        "consistent-date-clone",
        "error-message",
        "no-array-for-each",
        "no-invalid-remove-event-listener",
        "no-negation-in-equality-check",
        "no-static-only-class",
        "no-this-assignment",
        "no-unnecessary-array-flat-depth",
        "no-zero-fractions",
        "prefer-array-flat-map",
        "prefer-array-some",
        "prefer-blob-reading-methods",
        "prefer-dom-node-append",
        "prefer-math-min-max",
        "prefer-node-protocol",
        "prefer-response-static-json",
        "prefer-string-trim-start-end",
        "require-number-to-fixed-digits-argument",
        "throw-new-error",
    };
    var entries: [typescript.len + unicorn.len + 1]struct { []const u8, []const u8 } = undefined;
    for (typescript, 0..) |name, i| entries[i] = .{ name, "@typescript-eslint" };
    for (unicorn, typescript.len..) |name, i| entries[i] = .{ name, "unicorn" };
    entries[entries.len - 1] = .{ "avoid-new", "promise" };
    break :blk entries;
});

fn matchesRule(id: []const u8, rule_name: []const u8) bool {
    if (std.mem.eql(u8, id, rule_name)) return true;
    if (!std.mem.endsWith(u8, id, rule_name) or id.len <= rule_name.len) return false;
    const plugin = plugin_rules.get(rule_name) orelse return false;
    return id[id.len - rule_name.len - 1] == '/' and
        std.mem.eql(u8, id[0 .. id.len - rule_name.len - 1], plugin);
}

// ── Comment parsing ──────────────────────────────────────────

fn addComment(
    allocator: std.mem.Allocator,
    directives: *std.ArrayList(DisableDirective),
    source: []const u8,
    start: usize,
    end: usize,
    is_block: bool,
) !void {
    const body_end = if (is_block and end >= start + 4) end - 2 else end;
    if (body_end <= start + 2) return;
    const value = source[start + 2 .. body_end];

    if (try addEzDirective(allocator, directives, source, start, value)) return;

    // ESLint: `label value -- justification`.
    const text = trim(value[0..justificationStart(value)]);
    var label_end: usize = 0;
    while (label_end < text.len and spaceLen(text[label_end..]) == 0) label_end += 1;
    const label = text[0..label_end];
    const rest = trim(text[label_end..]);

    if (std.mem.eql(u8, label, "eslint-disable-next-line")) {
        const after = nextTerminator(source, end);
        if (after == source.len) return;
        const from = after + terminatorLen(source[after..]);
        try addRules(allocator, directives, rest, .{
            .kind = .lines,
            .rule_name = null,
            .from = @intCast(from),
            .to = @intCast(nextTerminator(source, from)),
        });
    } else if (std.mem.eql(u8, label, "eslint-disable-line")) {
        const line_end = nextTerminator(source, start);
        if (line_end < end) return; // ESLint rejects one that spans lines
        try addRules(allocator, directives, rest, .{
            .kind = .lines,
            .rule_name = null,
            .from = @intCast(lineStart(source, start)),
            .to = @intCast(line_end),
        });
    } else if (!is_block) {
        // ESLint reads the other comments from `/* */` only.
        return;
    } else if (std.mem.eql(u8, label, "eslint-disable")) {
        try addRules(allocator, directives, rest, .{ .kind = .eslint_disable, .rule_name = null, .from = @intCast(start) });
    } else if (std.mem.eql(u8, label, "eslint-enable")) {
        try addRules(allocator, directives, rest, .{ .kind = .eslint_enable, .rule_name = null, .from = @intCast(start) });
    } else if (std.mem.eql(u8, label, "eslint")) {
        try addConfig(allocator, directives, rest);
    }
}

/// Appends `directive` once for each rule in a comma-separated list, or once
/// for all rules when the list is empty.
fn addRules(
    allocator: std.mem.Allocator,
    directives: *std.ArrayList(DisableDirective),
    list: []const u8,
    directive: DisableDirective,
) !void {
    var it = std.mem.splitScalar(u8, list, ',');
    var any = false;
    while (it.next()) |item| {
        const name = unquote(trim(item));
        if (name.len == 0) continue;
        var d = directive;
        d.rule_name = name;
        try directives.append(allocator, d);
        any = true;
    }
    if (!any) try directives.append(allocator, directive);
}

/// `rule: off, other: [error, "always"]`. A comment with an entry that has no
/// valid severity is ignored as a whole.
fn addConfig(
    allocator: std.mem.Allocator,
    directives: *std.ArrayList(DisableDirective),
    text: []const u8,
) !void {
    const before = directives.items.len;
    var i: usize = 0;
    while (i < text.len) {
        // One entry ends at a comma outside brackets and quotes.
        var depth: u32 = 0;
        var quote: u8 = 0;
        var end = i;
        while (end < text.len) : (end += 1) {
            const c = text[end];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else switch (c) {
                '"', '\'' => quote = c,
                '[', '{' => depth += 1,
                ']', '}' => depth -|= 1,
                ',' => if (depth == 0) break,
                else => {},
            }
        }
        const entry = trim(text[i..end]);
        i = end + 1;
        if (entry.len == 0) continue;

        const colon = std.mem.indexOfScalar(u8, entry, ':') orelse return directives.shrinkRetainingCapacity(before);
        const name = unquote(trim(entry[0..colon]));
        var value = trim(entry[colon + 1 ..]);
        const in_array = value.len >= 2 and value[0] == '[' and value[value.len - 1] == ']';
        if (in_array) {
            value = value[1 .. value.len - 1];
            value = trim(value[0 .. std.mem.indexOfScalar(u8, value, ',') orelse value.len]);
        }
        const severity = parseSeverity(value) orelse return directives.shrinkRetainingCapacity(before);
        try directives.append(allocator, .{ .kind = .config, .rule_name = name, .from = 0, .severity = severity });
    }
}

fn parseSeverity(value: []const u8) ?Severity {
    const word = unquote(value);
    if (std.mem.eql(u8, word, "off")) return .off;
    if (std.mem.eql(u8, word, "warn")) return .warn;
    if (std.mem.eql(u8, word, "error")) return .@"error";
    // Numbers count only unquoted.
    if (std.mem.eql(u8, value, "0")) return .off;
    if (std.mem.eql(u8, value, "1")) return .warn;
    if (std.mem.eql(u8, value, "2")) return .@"error";
    return null;
}

fn addEzDirective(
    allocator: std.mem.Allocator,
    directives: *std.ArrayList(DisableDirective),
    source: []const u8,
    start: usize,
    value: []const u8,
) !bool {
    const trimmed = std.mem.trimStart(u8, value, " \t");

    const prefixes = [_][]const u8{ "ez-disable-next-line", "ez-disable", "ez-enable" };
    const which = for (prefixes, 0..) |prefix, i| {
        if (std.mem.startsWith(u8, trimmed, prefix)) break i;
    } else return false;
    const rest = trimmed[prefixes[which].len..];

    // After the keyword, must be end-of-string, whitespace, or '*' (for block comment end)
    if (rest.len > 0 and std.mem.indexOfScalar(u8, " \t*\r\n", rest[0]) == null) {
        return false; // e.g. "ez-disablefoo" is not a valid directive
    }

    var from = lineStart(source, start);
    var to: usize = 0;
    if (which == 0) {
        const after = nextTerminator(source, start);
        if (after == source.len) return true;
        from = after + terminatorLen(source[after..]);
        to = nextTerminator(source, from);
    }
    try directives.append(allocator, .{
        .kind = switch (which) {
            0 => .lines,
            1 => .ez_disable,
            else => .ez_enable,
        },
        .rule_name = parseEzRuleName(std.mem.trimStart(u8, rest, " \t")),
        .from = @intCast(from),
        .to = @intCast(to),
    });
    return true;
}

fn parseEzRuleName(text: []const u8) ?[]const u8 {
    if (text.len == 0) return null;
    // Skip block comment terminator
    if (text[0] == '*') return null;
    // Trim trailing whitespace and block comment terminator
    var end: usize = text.len;
    while (end > 0 and std.mem.indexOfScalar(u8, " \t\r\n*/", text[end - 1]) != null) {
        end -= 1;
    }
    if (end == 0) return null;
    return text[0..end];
}

// ── Text helpers ─────────────────────────────────────────────

/// Byte length of the line terminator at the start of `s`, or 0.
fn terminatorLen(s: []const u8) usize {
    if (s.len == 0) return 0;
    if (s[0] == '\n') return 1;
    if (s[0] == '\r') return if (s.len > 1 and s[1] == '\n') 2 else 1;
    if (std.mem.startsWith(u8, s, "\u{2028}") or std.mem.startsWith(u8, s, "\u{2029}")) return 3;
    return 0;
}

/// Offset of the first line terminator at or after `from`, or `source.len`.
fn nextTerminator(source: []const u8, from: usize) usize {
    var i = from;
    while (i < source.len and terminatorLen(source[i..]) == 0) i += 1;
    return i;
}

fn lineStart(source: []const u8, offset: usize) usize {
    var i = offset;
    while (i > 0) : (i -= 1) {
        if (source[i - 1] == '\n' or source[i - 1] == '\r') break;
        if (i >= 3 and terminatorLen(source[i - 3 ..]) == 3) break;
    }
    return i;
}

/// Byte length of the JavaScript `\s` character at the start of `s`, or 0.
fn spaceLen(s: []const u8) usize {
    if (s.len == 0) return 0;
    if (std.mem.indexOfScalar(u8, &std.ascii.whitespace, s[0]) != null) return 1;
    for ([_][]const u8{ "\u{a0}", "\u{feff}", "\u{2028}", "\u{2029}", "\u{3000}" }) |space| {
        if (std.mem.startsWith(u8, s, space)) return space.len;
    }
    return 0;
}

fn trim(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and spaceLen(s[start..]) > 0) start += spaceLen(s[start..]);
    var end = s.len;
    outer: while (end > start) {
        for ([_]usize{ 1, 2, 3 }) |n| {
            if (end - start >= n and spaceLen(s[end - n .. end]) == n) {
                end -= n;
                continue :outer;
            }
        }
        break;
    }
    return s[start..end];
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '"' or s[0] == '\'') and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}

/// Where `-- justification` begins: the first run of two or more hyphens with
/// white space on both sides.
fn justificationStart(value: []const u8) usize {
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        const space = spaceLen(value[i..]);
        if (space == 0) continue;
        var j = i + space;
        while (j < value.len and value[j] == '-') j += 1;
        if (j - i - space >= 2 and spaceLen(value[j..]) > 0) return i;
    }
    return value.len;
}

// ── Tests ────────────────────────────────────────────────────

test "parse disable-next-line" {
    const source = "const x = 1;\n// ez-disable-next-line no-unused-vars\nconst y = 2;\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expectEqual(@as(usize, 1), disables.directives.len);
    try std.testing.expectEqual(DisableDirective.Kind.lines, disables.directives[0].kind);
    try std.testing.expectEqualStrings("no-unused-vars", disables.directives[0].rule_name.?);
    try std.testing.expectEqual(at(source, 2), disables.directives[0].from);
}

test "parse disable/enable range" {
    const source = "// ez-disable no-console\nconsole.log('a');\nconsole.log('b');\n// ez-enable no-console\nconsole.log('c');\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expectEqual(@as(usize, 2), disables.directives.len);
    try std.testing.expectEqual(DisableDirective.Kind.ez_disable, disables.directives[0].kind);
    try std.testing.expectEqualStrings("no-console", disables.directives[0].rule_name.?);
    try std.testing.expectEqual(at(source, 0), disables.directives[0].from);
    try std.testing.expectEqual(DisableDirective.Kind.ez_enable, disables.directives[1].kind);
    try std.testing.expectEqualStrings("no-console", disables.directives[1].rule_name.?);
    try std.testing.expectEqual(at(source, 3), disables.directives[1].from);
}

test "parse all-rules disable" {
    const source = "// ez-disable\nconst x = 1;\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expectEqual(@as(usize, 1), disables.directives.len);
    try std.testing.expectEqual(DisableDirective.Kind.ez_disable, disables.directives[0].kind);
    try std.testing.expect(disables.directives[0].rule_name == null);
}

test "parse block comment" {
    const source = "const a = 1;\n/* ez-disable */\nconst b = 2;\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expectEqual(@as(usize, 1), disables.directives.len);
    try std.testing.expectEqual(DisableDirective.Kind.ez_disable, disables.directives[0].kind);
    try std.testing.expect(disables.directives[0].rule_name == null);
    try std.testing.expectEqual(at(source, 1), disables.directives[0].from);
}

test "isSuppressed next line" {
    const source = "// ez-disable-next-line no-unused-vars\nconst x = 1;\nconst y = 2;\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expect(disables.isSuppressed(at(source, 1), "no-unused-vars"));
    try std.testing.expect(!disables.isSuppressed(at(source, 2), "no-unused-vars"));
    try std.testing.expect(!disables.isSuppressed(at(source, 1), "no-console"));
}

test "isSuppressed range" {
    // Lines 0-4: normal, line 5: disable, lines 6-9: suppressed, line 10: enable, lines 11+: not suppressed
    const source = "line0\nline1\nline2\nline3\nline4\n// ez-disable no-console\nline6\nline7\nline8\nline9\n// ez-enable no-console\nline11\nline12\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expect(!disables.isSuppressed(at(source, 4), "no-console"));
    try std.testing.expect(disables.isSuppressed(at(source, 7), "no-console"));
    try std.testing.expect(disables.isSuppressed(at(source, 9), "no-console"));
    try std.testing.expect(!disables.isSuppressed(at(source, 12), "no-console"));
}

test "not suppressed in string" {
    const source = "const x = \"// ez-disable no-console\";\nconsole.log('hi');\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expectEqual(@as(usize, 0), disables.directives.len);
    try std.testing.expect(!disables.isSuppressed(at(source, 1), "no-console"));
}

test "empty source" {
    var disables = try InlineDisables.parse(std.testing.allocator, "");
    defer disables.deinit();

    try std.testing.expectEqual(@as(usize, 0), disables.directives.len);
}

test "InlineDisables.empty" {
    const disables = InlineDisables.empty();
    try std.testing.expectEqual(@as(usize, 0), disables.directives.len);
    try std.testing.expect(!disables.isSuppressed(0, "any-rule"));
}

/// Offset of the start of 0-indexed `line`.
fn at(source: []const u8, line: u32) u32 {
    var offset: usize = 0;
    for (0..line) |_| {
        const end = nextTerminator(source, offset);
        offset = end + terminatorLen(source[end..]);
    }
    return @intCast(offset);
}

/// Whether `rule` is suppressed at the first `X` in `source`.
fn suppressedAtMark(source: []const u8, rule: []const u8) !bool {
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();
    return disables.isSuppressed(@intCast(std.mem.indexOfScalar(u8, source, 'X').?), rule);
}

fn expectSuppressed(expected: bool, source: []const u8, rule: []const u8) !void {
    std.testing.expectEqual(expected, try suppressedAtMark(source, rule)) catch |err| {
        std.debug.print("rule {s} in: {s}\n", .{ rule, source });
        return err;
    };
}

test "eslint-disable and eslint-enable ranges" {
    try expectSuppressed(true, "/* eslint-disable */\nX", "no-debugger");
    try expectSuppressed(true, "/* eslint-disable no-eval, no-debugger */\nX", "no-debugger");
    try expectSuppressed(true, "/* eslint-disable 'no-debugger' -- why */\nX", "no-debugger");
    try expectSuppressed(true, "/*\n eslint-disable no-eval,\n no-debugger\n*/\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint-disable no-eval */\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint-disable no-eval no-debugger */\nX", "no-debugger");
    // From the comment onward, not from the start of its line.
    try expectSuppressed(false, "X /* eslint-disable */", "no-debugger");
    try expectSuppressed(true, "/* eslint-disable */ X", "no-debugger");
    try expectSuppressed(false, "/* eslint-disable */\n/* eslint-enable */\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint-disable */\n/* eslint-enable no-debugger */\nX", "no-debugger");
    try expectSuppressed(true, "/* eslint-disable */\n/* eslint-enable no-eval */\nX", "no-debugger");
    // A line comment cannot open a range.
    try expectSuppressed(false, "// eslint-disable\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint-disablefoo */\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint-disable */\n/* eslint-enable */\n// ez-enable\nX", "no-debugger");
    try expectSuppressed(true, "/* eslint-disable */\n// ez-enable\nX", "no-debugger");
}

test "eslint-disable-next-line and eslint-disable-line" {
    try expectSuppressed(true, "// eslint-disable-next-line no-debugger\nX", "no-debugger");
    try expectSuppressed(true, "/* eslint-disable-next-line */\nX", "no-debugger");
    // The line after the one the comment ends on.
    try expectSuppressed(true, "/* eslint-disable-next-line\n no-debugger */\nX", "no-debugger");
    try expectSuppressed(false, "// eslint-disable-next-line\n\nX", "no-debugger");
    try expectSuppressed(false, "// eslint-disable-next-line no-eval\nX", "no-debugger");
    try expectSuppressed(true, "// eslint-disable-next-line\r\nX", "no-debugger");
    try expectSuppressed(true, "// eslint-disable-next-line\rX", "no-debugger");
    try expectSuppressed(true, "X // eslint-disable-line no-debugger", "no-debugger");
    try expectSuppressed(true, "a\n/* eslint-disable-line */ X\nb", "no-debugger");
    try expectSuppressed(false, "// eslint-disable-line\nX", "no-debugger");
    try expectSuppressed(false, "X /* eslint-disable-line\n */", "no-debugger");
    // A block `eslint-enable` does not cancel a line directive.
    try expectSuppressed(true, "/* eslint-enable */ X // eslint-disable-line", "no-debugger");
}

test "eslint configuration comments" {
    try expectSuppressed(true, "/* eslint no-debugger: off */\nX", "no-debugger");
    try expectSuppressed(true, "X\n/* eslint no-debugger: 0 */", "no-debugger");
    try expectSuppressed(true, "/* eslint \"no-debugger\": \"off\", no-eval: 2 */\nX", "no-debugger");
    try expectSuppressed(true, "/* eslint quotes: [error, \"a,b\"], no-debugger: [off] -- why */\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint no-debugger: error */\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint no-eval: off */\nX", "no-debugger");
    try expectSuppressed(false, "// eslint no-debugger: off\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint no-debugger: \"0\" */\nX", "no-debugger");
    try expectSuppressed(false, "/* eslint no-debugger: off, no-eval: nope */\nX", "no-debugger");
    // Only the first comment for a rule counts.
    try expectSuppressed(false, "/* eslint no-debugger: warn */\n/* eslint no-debugger: off */\nX", "no-debugger");
}

test "plugin rule ids" {
    try expectSuppressed(true, "/* eslint-disable @typescript-eslint/no-explicit-any */ X", "no-explicit-any");
    try expectSuppressed(true, "/* eslint-disable unicorn/prefer-node-protocol */ X", "prefer-node-protocol");
    try expectSuppressed(true, "/* eslint unicorn/prefer-node-protocol: off */ X", "prefer-node-protocol");
    try expectSuppressed(false, "/* eslint-disable unicorn/no-explicit-any */ X", "no-explicit-any");
    try expectSuppressed(false, "/* eslint-disable @typescript-eslint/no-debugger */ X", "no-debugger");
    try expectSuppressed(false, "/* eslint-disable unicorn/no-nested-ternary */ X", "no-nested-ternary");
}
