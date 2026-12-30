const std = @import("std");
const Ast = @import("es_parser").ast.Ast;
const Span = @import("es_parser").span.Span;
const upstream_rules = @import("upstream_rules.zig");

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
        ez_line,
        eslint_disable, // /* eslint-disable */ — from the comment onward
        eslint_enable,
        eslint_line,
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

        var lines: Lines = .{};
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
                    try addComment(allocator, &directives, &lines, source, comment_start, end, false);
                    i = end;
                    state = .normal;
                },
                .block_comment => {
                    if (c == '*' and i + 1 < source.len and source[i + 1] == '/') {
                        i += 2;
                        try addComment(allocator, &directives, &lines, source, comment_start, i, true);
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
    ///
    /// The lexer cannot tell JSX from TypeScript in `.tsx`, so it lists what
    /// looks like a comment in JSX text too. `tree` says where the text is.
    pub fn parseFromComments(
        allocator: std.mem.Allocator,
        source: []const u8,
        comment_starts: []const u32,
        comment_ends: []const u32,
        comment_kinds: []const u8,
        tree: *const Ast,
    ) !InlineDisables {
        var directives: std.ArrayList(DisableDirective) = .empty;
        errdefer directives.deinit(allocator);

        var lines: Lines = .{};
        var jsx_text: ?[]const Range = null;
        defer if (jsx_text) |ranges| allocator.free(ranges);

        const n = @min(@min(comment_starts.len, comment_ends.len), comment_kinds.len);
        for (comment_starts[0..n], comment_ends[0..n], comment_kinds[0..n]) |c_start, c_end, kind| {
            // Bail if bounds look corrupt, and skip `#!` and HTML-like comments.
            if (c_start + 2 > c_end or c_end > source.len or source[c_start] != '/') continue;
            const before = directives.items.len;
            try addComment(allocator, &directives, &lines, source, c_start, c_end, kind == 1);
            // Only a comment that says something is worth looking up.
            if (directives.items.len == before) continue;
            if (jsx_text == null) jsx_text = try jsxTextRanges(allocator, tree);
            if (inRanges(jsx_text.?, c_start)) directives.shrinkRetainingCapacity(before);
        }

        return .{
            .directives = try directives.toOwnedSlice(allocator),
            .allocator = allocator,
        };
    }

    /// Whether a diagnostic starting at byte `offset` for `rule_name` is suppressed.
    pub fn isSuppressed(self: *const InlineDisables, offset: u32, rule_name: []const u8) bool {
        return self.severityAt(offset, rule_name) == .off;
    }

    /// The severity after source directives. Null keeps the diagnostic's
    /// original severity. The first configuration comment for each ID wins.
    pub fn severityAt(self: *const InlineDisables, offset: u32, rule_name: []const u8) ?Severity {
        var first: ?Severity = null;
        var core: ?Severity = null;
        var plugin: ?DisableDirective = null;
        for (self.directives) |d| {
            if (d.kind != .config) continue;
            const id = d.rule_name.?;
            const bare = std.mem.eql(u8, id, rule_name);
            if (!bare and !matchesAlias(id, rule_name)) continue;
            if (first == null) first = d.severity;
            if (bare) {
                if (core == null) core = d.severity;
            } else if (plugin == null) {
                plugin = d;
            }
        }

        // Both upstream IDs can configure the same native rule. Evaluate
        // ESLint disables against each ID and keep the strongest surviving
        // severity on the native diagnostic.
        if (core != null and plugin != null and upstream_rules.eslint.has(rule_name)) {
            const extension = plugin.?;
            const base = if (self.isDisabled(offset, rule_name, rule_name)) .off else core.?;
            const extended = if (self.isDisabled(offset, rule_name, extension.rule_name)) .off else extension.severity;
            return if (@backingInt(base) >= @backingInt(extended)) base else extended;
        }

        if (self.isDisabled(offset, rule_name, null)) return .off;
        return first;
    }

    fn isDisabled(self: *const InlineDisables, offset: u32, rule_name: []const u8, eslint_id: ?[]const u8) bool {
        // The ez and ESLint ranges are separate: `ez-enable` does not undo
        // `eslint-disable`, nor the other way round.
        var ez = false;
        var eslint = false;
        var lines = false;
        for (self.directives) |d| {
            if (d.kind == .config or d.from > offset) continue;
            if (d.rule_name) |id| {
                const exact = switch (d.kind) {
                    .eslint_disable, .eslint_enable, .eslint_line => eslint_id,
                    else => null,
                };
                if (exact) |name| {
                    if (!std.mem.eql(u8, id, name)) continue;
                } else if (!std.mem.eql(u8, id, rule_name) and !matchesAlias(id, rule_name)) continue;
            }

            switch (d.kind) {
                .ez_disable => ez = true,
                .ez_enable => ez = false,
                .eslint_disable => eslint = true,
                .eslint_enable => eslint = false,
                .ez_line, .eslint_line => lines = lines or offset <= d.to,
                .config => unreachable,
            }
        }
        return ez or eslint or lines;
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
        "max-params",
        "method-signature-style",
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
    const promise = [_][]const u8{
        "avoid-new",
        "no-new-statics",
    };
    var entries: [typescript.len + unicorn.len + promise.len]struct { []const u8, []const u8 } = undefined;
    for (typescript, 0..) |name, i| entries[i] = .{ name, "@typescript-eslint" };
    for (unicorn, typescript.len..) |name, i| entries[i] = .{ name, "unicorn" };
    for (promise, typescript.len + unicorn.len..) |name, i| entries[i] = .{ name, "promise" };
    break :blk entries;
});

fn matchesAlias(id: []const u8, rule_name: []const u8) bool {
    if (!std.mem.endsWith(u8, id, rule_name) or id.len <= rule_name.len) return false;
    const plugin = plugin_rules.get(rule_name) orelse return false;
    return id[id.len - rule_name.len - 1] == '/' and
        std.mem.eql(u8, id[0 .. id.len - rule_name.len - 1], plugin);
}

// ── JSX text ─────────────────────────────────────────────────

const Range = struct { start: u32, end: u32 };

/// The byte ranges of all JSX text, sorted.
fn jsxTextRanges(allocator: std.mem.Allocator, tree: *const Ast) ![]const Range {
    var ranges: std.ArrayList(Range) = .empty;
    errdefer ranges.deinit(allocator);
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        switch (tag) {
            .jsx_text_node => {
                const span = tree.nodeSpan(@fromBackingInt(@intCast(i)));
                try ranges.append(allocator, .{ .start = span.start, .end = span.end });
            },
            // Text without tokens: only white space and comment-like text.
            .jsx_gap_node => {
                const data = tree.nodes.items(.data)[i];
                try ranges.append(allocator, .{ .start = @backingInt(data.lhs), .end = @backingInt(data.rhs) });
            },
            else => {},
        }
    }
    std.mem.sort(Range, ranges.items, {}, struct {
        fn lessThan(_: void, a: Range, b: Range) bool {
            return a.start < b.start;
        }
    }.lessThan);
    return ranges.toOwnedSlice(allocator);
}

fn inRanges(ranges: []const Range, offset: u32) bool {
    // The last range starting at or before `offset`; text ranges do not nest.
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (ranges[mid].start <= offset) low = mid + 1 else high = mid;
    }
    return low > 0 and offset < ranges[low - 1].end;
}

// ── Comment parsing ──────────────────────────────────────────

/// Bounds of the lines last looked at, so that many comments on one long line
/// do not each scan it again.
const Lines = struct {
    comment: Line = .{},
    target: Line = .{},
};

const Line = struct {
    start: usize = 1,
    end: usize = 0,

    /// The line containing `offset`.
    fn at(self: *Line, source: []const u8, offset: usize) Line {
        if (offset < self.start or offset > self.end) {
            self.* = .{ .start = lineStart(source, offset), .end = nextTerminator(source, offset) };
        }
        return self.*;
    }
};

fn addComment(
    allocator: std.mem.Allocator,
    directives: *std.ArrayList(DisableDirective),
    lines: *Lines,
    source: []const u8,
    start: usize,
    end: usize,
    is_block: bool,
) !void {
    const body_end = if (is_block and end >= start + 4) end - 2 else end;
    if (body_end <= start + 2) return;
    const value = source[start + 2 .. body_end];

    if (try addEzDirective(allocator, directives, lines, source, start, end, value)) return;

    // ESLint: `label value -- justification`.
    const text = trim(value[0..justificationStart(value)]);
    var label_end: usize = 0;
    while (label_end < text.len and spaceLen(text[label_end..]) == 0) label_end += 1;
    const label = text[0..label_end];
    const rest = trim(text[label_end..]);

    if (std.mem.eql(u8, label, "eslint-disable-next-line")) {
        const after = lines.comment.at(source, end).end;
        if (after == source.len) return;
        const from = after + terminatorLen(source[after..]);
        try addRules(allocator, directives, rest, .{
            .kind = .eslint_line,
            .rule_name = null,
            .from = @intCast(from),
            .to = @intCast(lines.target.at(source, from).end),
        });
    } else if (std.mem.eql(u8, label, "eslint-disable-line")) {
        const line = lines.comment.at(source, start);
        if (line.end < end) return; // ESLint rejects one that spans lines
        try addRules(allocator, directives, rest, .{
            .kind = .eslint_line,
            .rule_name = null,
            .from = @intCast(line.start),
            .to = @intCast(line.end),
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

// ── `/* eslint ... */` ───────────────────────────────────────

const RuleSetting = struct {
    /// Null when it is invalid.
    severity: ?Severity,
    options: []const std.json.Value = &.{},
};

/// The settings by rule name. A repeated name keeps its last one.
const RuleConfig = std.StringArrayHashMapUnmanaged(RuleSetting);

/// `rule: off, other: [error, "always"]`, read the way ESLint reads it: as
/// `levn` does, and failing that as JSON with the quotes and commas left out.
/// `ruleOptions` reads the options.
fn addConfig(
    allocator: std.mem.Allocator,
    directives: *std.ArrayList(DisableDirective),
    text: []const u8,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const config = try parseLevn(arena, text) orelse try parseLoose(arena, text) orelse return;
    // The keys may be copies, while directives borrow from the source. A key
    // that is no word of `text` names no rule.
    var words: std.StringHashMapUnmanaged([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n\"',:[]{}()");
    while (it.next()) |word| try words.put(arena, word, word);

    for (config.keys(), config.values()) |name, setting| {
        try directives.append(allocator, .{
            .kind = .config,
            .rule_name = words.get(name) orelse continue,
            .from = 0,
            .severity = setting.severity orelse continue,
        });
    }
}

/// The options that the first `eslint` comment to configure `rule` gives it.
/// Null when it gives none.
pub fn ruleOptions(
    arena: std.mem.Allocator,
    source: []const u8,
    comments: Comments,
    tree: *const Ast,
    rule: []const u8,
) !?[]const std.json.Value {
    var jsx_text: ?[]const Range = null;
    const n = @min(@min(comments.starts.len, comments.ends.len), comments.kinds.len);
    for (comments.starts[0..n], comments.ends[0..n], comments.kinds[0..n]) |start, end, kind| {
        const text, const label = blockDirective(source, start, end, kind) orelse continue;
        if (!std.mem.eql(u8, label, "eslint")) continue;
        if (jsx_text == null) jsx_text = try jsxTextRanges(arena, tree);
        if (inRanges(jsx_text.?, start)) continue;
        const list = text[label.len..];
        const config = try parseLevn(arena, list) orelse try parseLoose(arena, list) orelse continue;
        const setting = config.get(rule) orelse continue;
        return if (setting.options.len > 0) setting.options else null;
    }
    return null;
}

/// `levn.parse("Object", text)`. Null when it throws or a severity is invalid.
fn parseLevn(arena: std.mem.Allocator, text: []const u8) !?RuleConfig {
    var levn: Levn = .{ .arena = arena, .tokens = try tokenize(arena, text) };
    const braces = levn.consume("{");
    // Keys as written: `a` and `"a"` differ until they are unquoted.
    var written: RuleConfig = .empty;
    while (levn.peek()) |next| {
        if (braces and std.mem.eql(u8, next, "}")) break;
        // A key runs to the next `:`, commas and all.
        const key = try levn.value(":");
        if (!levn.consume(":")) return null;
        const setting = try levn.element(if (braces) ",}" else ",") orelse return null;
        try written.put(arena, key, .{ .severity = setting.severity, .options = switch (setting.value) {
            .array => |array| if (array.items.len > 0) array.items[1..] else &.{},
            else => &.{},
        } });
        _ = levn.consume(",");
    }
    if (braces and !levn.consume("}")) return null;
    if (levn.peek() != null) return null;
    var config: RuleConfig = .empty;
    for (written.keys(), written.values()) |key, setting| try config.put(arena, unquote(key), setting);
    for (config.values()) |setting| if (setting.severity == null) return null;
    return config;
}

const Levn = struct {
    arena: std.mem.Allocator,
    tokens: []const []const u8,
    i: usize = 0,
    /// How many brackets are open.
    depth: u32 = 0,

    const Element = struct { severity: ?Severity, value: std.json.Value };

    fn peek(self: *const Levn) ?[]const u8 {
        return if (self.i < self.tokens.len) self.tokens[self.i] else null;
    }

    fn consume(self: *Levn, token: []const u8) bool {
        const next = self.peek() orelse return false;
        if (!std.mem.eql(u8, next, token)) return false;
        self.i += 1;
        return true;
    }

    /// The tokens up to one of the characters in `until`, joined.
    fn value(self: *Levn, until: []const u8) ![]const u8 {
        const first = self.i;
        while (self.peek()) |next| : (self.i += 1) {
            if (next.len == 1 and std.mem.indexOfScalar(u8, until, next[0]) != null) break;
        }
        const taken = self.tokens[first..self.i];
        return if (taken.len == 1) taken[0] else std.mem.concat(self.arena, u8, taken);
    }

    /// One value. Null when it does not parse.
    fn element(self: *Levn, until: []const u8) error{OutOfMemory}!?Element {
        // Deeper than any rule's options; recursion has to stop somewhere.
        if (self.depth == 64) return null;
        self.depth += 1;
        defer self.depth -= 1;
        // `[severity, options...]`, `(...)` alike.
        for ([_][2][]const u8{ .{ "[", "]" }, .{ "(", ")" } }) |pair| {
            if (!self.consume(pair[0])) continue;
            const inner_until = if (pair[1][0] == ']') ",]" else ",)";
            var first: ?Severity = null;
            var items: std.json.Array = .init(self.arena);
            var is_first = true;
            while (self.peek()) |next| {
                if (std.mem.eql(u8, next, pair[1])) break;
                const nested = std.mem.eql(u8, next, "[") or std.mem.eql(u8, next, "(") or std.mem.eql(u8, next, "{");
                const item = try self.element(inner_until) orelse return null;
                if (is_first and !nested) first = item.severity;
                is_first = false;
                try items.append(item.value);
                _ = self.consume(",");
            }
            if (!self.consume(pair[1])) return null;
            return .{ .severity = first, .value = .{ .array = items } };
        }
        if (self.consume("{")) {
            var object: std.json.ObjectMap = .empty;
            while (self.peek()) |next| {
                if (std.mem.eql(u8, next, "}")) break;
                const key = try self.value(":");
                if (!self.consume(":")) return null;
                const item = try self.element(",}") orelse return null;
                try object.put(self.arena, try unescape(self.arena, key), item.value);
                _ = self.consume(",");
            }
            if (!self.consume("}")) return null;
            return .{ .severity = null, .value = .{ .object = object } };
        }
        const text = try self.value(until);
        return .{ .severity = castSeverity(text), .value = try castValue(self.arena, text) };
    }
};

/// The tokens of `levn`: strings, regexes, `#dates#`, punctuation and words,
/// which may hold spaces.
fn tokenize(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var tokens: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    // A search for a closing character that failed once will fail again.
    var unclosed: [4]bool = @splat(false);
    while (i < text.len) {
        const c = text[i];
        if (spaceLen(text[i..]) > 0) {
            i += spaceLen(text[i..]);
            continue;
        }
        var end: ?usize = null;
        if (std.mem.indexOfScalar(u8, "\"'/#", c)) |kind| {
            if (!unclosed[kind]) {
                var j = i + 1;
                while (j < text.len and text[j] != c) : (j += 1) {
                    if (text[j] == '\\' and c != '#' and j + 1 < text.len) j += 1;
                }
                if (j < text.len) {
                    end = j + 1;
                    if (c == '/') while (end.? < text.len and std.ascii.isAlphabetic(text[end.?])) {
                        end.? += 1;
                    };
                } else unclosed[kind] = true;
            }
        }
        if (end == null and isPunctuator(c)) end = i + 1;
        if (end == null) {
            var word_end = i;
            var j = i;
            while (j < text.len and !isPunctuator(text[j])) {
                const space = spaceLen(text[j..]);
                j += @max(space, 1);
                if (space == 0) word_end = j;
            }
            end = word_end;
        }
        try tokens.append(arena, text[i..end.?]);
        i = end.?;
    }
    return tokens.items;
}

fn isPunctuator(c: u8) bool {
    return std.mem.indexOfScalar(u8, "[](){}:,", c) != null;
}

/// The value `levn` makes of an unquoted or quoted one.
fn castValue(arena: std.mem.Allocator, value: []const u8) !std.json.Value {
    if (std.mem.eql(u8, value, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, value, "false")) return .{ .bool = false };
    if (std.mem.eql(u8, value, "null") or std.mem.eql(u8, value, "undefined")) return .null;
    if (value.len > 0 and std.mem.indexOfScalar(u8, "+-.0123456789", value[0]) != null) {
        if (std.fmt.parseFloat(f64, value)) |number| return .{ .float = number } else |_| {}
    }
    return .{ .string = try unescape(arena, value) };
}

/// The text of a string without its quotes, with the escapes of `levn`.
fn unescape(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const text = unquote(value);
    if (text.len == value.len or std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '\\' or i + 1 == text.len) {
            try result.append(arena, text[i]);
            continue;
        }
        i += 1;
        try result.append(arena, switch (text[i]) {
            'b' => 0x08,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'u' => {
                const unit = if (i + 5 <= text.len) std.fmt.parseInt(u16, text[i + 1 ..][0..4], 16) catch null else null;
                var buffer: [3]u8 = undefined;
                const len = std.unicode.wtf8Encode(unit orelse {
                    try result.appendSlice(arena, "\\u");
                    continue;
                }, &buffer) catch unreachable;
                try result.appendSlice(arena, buffer[0..len]);
                i += 4;
                continue;
            },
            else => |c| c,
        });
    }
    return result.items;
}

/// The severity `levn` and ESLint make of an unquoted or quoted value.
fn castSeverity(value: []const u8) ?Severity {
    const word = unquote(value);
    if (std.mem.eql(u8, word, "off")) return .off;
    if (std.mem.eql(u8, word, "warn")) return .warn;
    if (std.mem.eql(u8, word, "error")) return .@"error";
    // A quoted number stays a string; an unquoted one is `Number(value)`,
    // which is 0 for nothing at all.
    if (word.len != value.len) return null;
    if (value.len == 0) return .off;
    for (value) |c| if (std.mem.indexOfScalar(u8, "0123456789+-.eExXoObB", c) == null) return null;
    const number: f64 = if (std.fmt.parseInt(u64, value, 0)) |int|
        @floatFromInt(int)
    else |_|
        std.fmt.parseFloat(f64, value) catch return null;
    return severityOfNumber(number);
}

fn severityOfNumber(number: f64) ?Severity {
    if (number == 0) return .off;
    if (number == 1) return .warn;
    if (number == 2) return .@"error";
    return null;
}

/// ESLint's fallback for entries without commas. Null when it rejects the
/// comment.
fn parseLoose(arena: std.mem.Allocator, text: []const u8) !?RuleConfig {
    // Quote each `name:`.
    var json: std.ArrayList(u8) = .empty;
    try json.append(arena, '{');
    var i: usize = 0;
    while (i < text.len) {
        var end = i;
        while (end < text.len and isNameChar(text[end])) end += 1;
        if (end == i) {
            try json.append(arena, text[i]);
            i += 1;
            continue;
        }
        const is_key = end < text.len and text[end] == ':';
        if (is_key) try json.append(arena, '"');
        try json.appendSlice(arena, text[i..end]);
        if (is_key) try json.append(arena, '"');
        i = end;
    }
    try json.append(arena, '}');

    // Add the first missing comma, after a number or `]`.
    for (json.items, 0..) |c, index| {
        if (c != ']' and !std.ascii.isDigit(c)) continue;
        var end = index + 1;
        while (spaceLen(json.items[end..]) > 0) end += spaceLen(json.items[end..]);
        if (end == index + 1 or end == json.items.len or json.items[end] != '"') continue;
        try json.replaceRange(arena, index + 1, end - index - 1, ",");
        break;
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, json.items, .{
        .duplicate_field_behavior = .use_last,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;

    var config: RuleConfig = .empty;
    for (parsed.object.keys(), parsed.object.values()) |name, entry| {
        var value = entry;
        var options: []const std.json.Value = &.{};
        if (value == .array and value.array.items.len > 0) {
            options = value.array.items[1..];
            value = value.array.items[0];
        }
        try config.put(arena, name, .{ .options = options, .severity = switch (value) {
            .integer => |int| severityOfNumber(@floatFromInt(int)),
            .float => |float| severityOfNumber(float),
            .string => |string| if (std.mem.eql(u8, string, "off"))
                .off
            else if (std.mem.eql(u8, string, "warn"))
                .warn
            else if (std.mem.eql(u8, string, "error"))
                .@"error"
            else
                null,
            else => null,
        } });
    }
    return config;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '/';
}

fn addEzDirective(
    allocator: std.mem.Allocator,
    directives: *std.ArrayList(DisableDirective),
    lines: *Lines,
    source: []const u8,
    start: usize,
    end: usize,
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

    const line = lines.comment.at(source, start);
    var from = line.start;
    var to: usize = 0;
    if (which == 0) {
        // As in ESLint, the next line is the one after the comment ends.
        const after = lines.comment.at(source, end).end;
        if (after == source.len) return true;
        from = after + terminatorLen(source[after..]);
        to = lines.target.at(source, from).end;
    }
    try directives.append(allocator, .{
        .kind = switch (which) {
            0 => .ez_line,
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

// ── Globals ──────────────────────────────────────────────────

pub const GlobalSetting = enum { off, readonly, writable };

/// The names set by `global` comments. The keys borrow from the source.
pub const InlineGlobals = std.StringHashMapUnmanaged(GlobalSetting);

/// The lexer's comment list, as `parseFromComments` takes it.
pub const Comments = struct {
    starts: []const u32 = &.{},
    ends: []const u32 = &.{},
    kinds: []const u8 = &.{},
};

/// The setting a value stands for, or null when ESLint rejects it. A name
/// without a value is read-only.
pub fn globalSetting(value: ?[]const u8) ?GlobalSetting {
    const text = value orelse return .readonly;
    const values = std.StaticStringMap(GlobalSetting).initComptime(.{
        .{ "off", .off },
        .{ "true", .writable },
        .{ "writable", .writable },
        .{ "writeable", .writable },
        .{ "false", .readonly },
        .{ "readable", .readonly },
        .{ "readonly", .readonly },
    });
    return values.get(text);
}

/// The text of a block comment without its justification, and the word it starts
/// with. Null for other comments and for an unterminated one, which has no `*/`.
fn blockDirective(source: []const u8, start: u32, end: u32, kind: u8) ?struct { []const u8, []const u8 } {
    if (kind != 1 or start + 4 > end or end > source.len or source[start] != '/') return null;
    const value = source[start + 2 .. end - 2];
    const text = trim(value[0..justificationStart(value)]);
    var label_end: usize = 0;
    while (label_end < text.len and spaceLen(text[label_end..]) == 0) label_end += 1;
    return .{ text, text[0..label_end] };
}

/// The globals named by `/* global */` and `/* globals */` comments. The last
/// valid setting of a name wins.
pub fn parseGlobals(
    allocator: std.mem.Allocator,
    source: []const u8,
    comments: Comments,
    tree: *const Ast,
) !InlineGlobals {
    var globals: InlineGlobals = .empty;
    errdefer globals.deinit(allocator);

    var jsx_text: ?[]const Range = null;
    defer if (jsx_text) |ranges| allocator.free(ranges);

    const n = @min(@min(comments.starts.len, comments.ends.len), comments.kinds.len);
    for (comments.starts[0..n], comments.ends[0..n], comments.kinds[0..n]) |start, end, kind| {
        const text, const label = blockDirective(source, start, end, kind) orelse continue;
        if (!std.mem.eql(u8, label, "global") and !std.mem.eql(u8, label, "globals")) continue;
        if (jsx_text == null) jsx_text = try jsxTextRanges(allocator, tree);
        if (inRanges(jsx_text.?, start)) continue;
        try addGlobals(allocator, &globals, text[label.len..]);
    }
    return globals;
}

/// A variable that a `global` comment declares.
pub const DeclaredGlobal = struct {
    setting: GlobalSetting,
    /// Where the first comment that declares it has its name.
    name_span: Span,
};

pub const VariableDirectives = struct {
    /// The names in `/* exported */` comments.
    exported: std.StringArrayHashMapUnmanaged(void) = .empty,
    globals: std.StringArrayHashMapUnmanaged(DeclaredGlobal) = .empty,
};

/// The comments that name variables. The keys borrow from the source.
pub fn variableDirectives(
    arena: std.mem.Allocator,
    source: []const u8,
    comments: Comments,
    tree: *const Ast,
) !VariableDirectives {
    var result: VariableDirectives = .{};
    var jsx_text: ?[]const Range = null;
    const n = @min(@min(comments.starts.len, comments.ends.len), comments.kinds.len);
    for (comments.starts[0..n], comments.ends[0..n], comments.kinds[0..n]) |start, end, kind| {
        const text, const label = blockDirective(source, start, end, kind) orelse continue;
        const is_exported = std.mem.eql(u8, label, "exported");
        if (!is_exported and !std.mem.eql(u8, label, "global") and !std.mem.eql(u8, label, "globals")) continue;
        if (jsx_text == null) jsx_text = try jsxTextRanges(arena, tree);
        if (inRanges(jsx_text.?, start)) continue;
        const list = text[label.len..];
        if (is_exported) {
            var names = std.mem.splitScalar(u8, list, ',');
            while (names.next()) |entry| {
                var name = trim(entry);
                if (name.len >= 2 and (name[0] == '"' or name[0] == '\'') and name[name.len - 1] == name[0]) name = name[1 .. name.len - 1];
                if (name.len > 0) try result.exported.put(arena, name, {});
            }
            continue;
        }
        var globals: InlineGlobals = .empty;
        try addGlobals(arena, &globals, list);
        const names = try namesInComment(arena, source, start, end);
        var iterator = globals.iterator();
        while (iterator.next()) |entry| {
            const name = entry.key_ptr.*;
            const found = try result.globals.getOrPut(arena, name);
            if (!found.found_existing) found.value_ptr.name_span = names.get(name) orelse .{ .start = start + 2, .end = start + 3 };
            found.value_ptr.setting = entry.value_ptr.*;
        }
    }
    return result;
}

/// Where ESLint reports the names of a `global` comment: their first
/// occurrences, by name.
fn namesInComment(arena: std.mem.Allocator, source: []const u8, start: u32, end: u32) !std.StringHashMapUnmanaged(Span) {
    var names: std.StringHashMapUnmanaged(Span) = .empty;
    const value = source[start + 2 .. end - 2];
    var i = (std.mem.indexOf(u8, value, "global") orelse 0) + "global".len;
    var follows_colon = true;
    while (i < value.len) {
        const space = spaceLen(value[i..]);
        if (space > 0 or value[i] == ',' or value[i] == ':') {
            follows_colon = value[i] == ':';
            i += @max(space, 1);
            continue;
        }
        const from = i;
        while (i < value.len and value[i] != ',' and value[i] != ':' and spaceLen(value[i..]) == 0) i += 1;
        if (follows_colon) continue;
        const found = try names.getOrPut(arena, value[from..i]);
        if (!found.found_existing) found.value_ptr.* = .{
            .start = start + 2 + @as(u32, @intCast(from)),
            .end = start + 2 + @as(u32, @intCast(i)),
        };
    }
    return names;
}

/// Reads `name`, `name:value` entries separated by commas or white space, with
/// white space allowed around the colon.
fn addGlobals(allocator: std.mem.Allocator, globals: *InlineGlobals, list: []const u8) !void {
    var i: usize = 0;
    while (true) {
        i = skipSeparators(list, i);
        if (i >= list.len) return;
        const name_start = i;
        i = wordEnd(list, i);
        const name = list[name_start..i];
        var value: ?[]const u8 = null;
        var part: usize = 0;
        while (true) : (part += 1) {
            const colon = skipSpaces(list, i);
            if (colon >= list.len or list[colon] != ':') break;
            const value_start = skipSpaces(list, colon + 1);
            i = wordEnd(list, value_start);
            // As in ESLint, what follows a second colon is ignored.
            if (part == 0) value = list[value_start..i];
        }
        if (name.len == 0) continue;
        if (globalSetting(value)) |setting| try globals.put(allocator, name, setting);
    }
}

fn skipSpaces(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and spaceLen(s[i..]) > 0) i += spaceLen(s[i..]);
    return i;
}

fn skipSeparators(s: []const u8, from: usize) usize {
    var i = skipSpaces(s, from);
    while (i < s.len and s[i] == ',') i = skipSpaces(s, i + 1);
    return i;
}

fn wordEnd(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and s[i] != ':' and s[i] != ',' and spaceLen(s[i..]) == 0) i += 1;
    return i;
}

// ── Tests ────────────────────────────────────────────────────

test "parse disable-next-line" {
    const source = "const x = 1;\n// ez-disable-next-line no-unused-vars\nconst y = 2;\n";
    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();

    try std.testing.expectEqual(@as(usize, 1), disables.directives.len);
    try std.testing.expectEqual(DisableDirective.Kind.ez_line, disables.directives[0].kind);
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

test "ez-disable-next-line counts from the line the comment ends on" {
    const source = "/* ez-disable-next-line no-debugger\n*/ X\nY\n";
    try expectSuppressed(false, source, "no-debugger");
    try expectSuppressed(true, "/* ez-disable-next-line no-debugger\n*/\nX", "no-debugger");
    try expectSuppressed(true, "/* ez-disable-next-line no-debugger\r\n*/\r\nX", "no-debugger");

    var disables = try InlineDisables.parse(std.testing.allocator, source);
    defer disables.deinit();
    const y: u32 = @intCast(std.mem.indexOfScalar(u8, source, 'Y').?);
    try std.testing.expect(disables.isSuppressed(y, "no-debugger"));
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

test "eslint configuration comments are read as ESLint reads them" {
    const off = [_][]const u8{
        "no-debugger: off, no-debugger: off",
        "no-debugger: 2, no-debugger: off", // the last entry wins
        "no-debugger:0 no-eval:2", // commas may be left out once
        "\"no-debugger\": 0 \"no-eval\": 2",
        "no-debugger:", // `Number("")` is 0
        "no-debugger: off,, no-eval: 2", // the second key is `,no-eval`
        "no-debugger: (off)",
        "no-debugger: off, \"no-eval\": off",
    };
    const ignored = [_][]const u8{
        "no-debugger: off, no-debugger: 2",
        "no-debugger:0 no-eval:2 no-var:2",
        ", no-debugger: off", // the key is `,no-debugger`
        "no-debugger: off,,",
        "no-debugger off",
        "no-debugger: off, no-eval: nope",
        "no-debugger: [[off]]",
        "@typescript-eslint/x:0 no-debugger:0",
    };
    var buffer: [128]u8 = undefined;
    for (off) |list| {
        try expectSuppressed(true, try std.fmt.bufPrint(&buffer, "/* eslint {s} */\nX", .{list}), "no-debugger");
    }
    // In a list ESLint accepts only by its JSON fallback, a bad severity
    // drops that rule alone.
    try expectSuppressed(true, "/* eslint \"no-debugger\": \"off\", \"no-eval\": \"nope\" */ X", "no-debugger");
    for (ignored) |list| {
        try expectSuppressed(false, try std.fmt.bufPrint(&buffer, "/* eslint {s} */\nX", .{list}), "no-debugger");
    }
}

test "deeply nested configuration comment" {
    const source = "/* eslint a: " ++ @as([100_000]u8, @splat('[')) ++ " */ X";
    try expectSuppressed(false, source, "no-debugger");
}

test "plugin rule ids" {
    try expectSuppressed(true, "/* eslint-disable @typescript-eslint/no-explicit-any */ X", "no-explicit-any");
    try expectSuppressed(true, "/* eslint-disable unicorn/prefer-node-protocol */ X", "prefer-node-protocol");
    try expectSuppressed(true, "/* eslint unicorn/prefer-node-protocol: off */ X", "prefer-node-protocol");
    try expectSuppressed(false, "/* eslint-disable unicorn/no-explicit-any */ X", "no-explicit-any");
    try expectSuppressed(true, "/* eslint-disable promise/no-new-statics */ X", "no-new-statics");
    // ez registers these extensions apart from the core rules.
    try expectSuppressed(false, "/* eslint-disable @typescript-eslint/init-declarations */ X", "init-declarations");
    try expectSuppressed(false, "/* eslint-disable @typescript-eslint/no-array-constructor */ X", "no-array-constructor");
    try expectSuppressed(false, "/* eslint-disable @typescript-eslint/no-debugger */ X", "no-debugger");
    try expectSuppressed(false, "/* eslint-disable unicorn/no-nested-ternary */ X", "no-nested-ternary");
}

test "global comment entries" {
    var globals: InlineGlobals = .empty;
    defer globals.deinit(std.testing.allocator);
    try addGlobals(std.testing.allocator, &globals, " a, b:writable c : off ,d\t:\ntrue e: f:bogus g:false:x, :off");

    try std.testing.expectEqual(5, globals.count());
    try std.testing.expectEqual(GlobalSetting.readonly, globals.get("a").?);
    try std.testing.expectEqual(GlobalSetting.writable, globals.get("b").?);
    try std.testing.expectEqual(GlobalSetting.off, globals.get("c").?);
    try std.testing.expectEqual(GlobalSetting.writable, globals.get("d").?);
    try std.testing.expectEqual(GlobalSetting.readonly, globals.get("g").?);
}
