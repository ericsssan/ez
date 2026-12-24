const std = @import("std");
const testing = std.testing;
const ez = @import("ez");
const Lexer = ez.Lexer;
const Parser = ez.Parser;
const SemanticAnalyzer = ez.semantic.SemanticAnalyzer;
const linter = ez.linter;
const LintDiagnostic = ez.lint_context.LintDiagnostic;
const Config = ez.config.Config;
const RuleSeverity = ez.config.RuleSeverity;
const InlineDisables = ez.inline_disable.InlineDisables;

// ── Config Integration Tests ─────────────────────────────────
// Tests the full config chain: config → severity overrides →
// inline disables → final diagnostic output.

fn lintWithConfig(source: []const u8, config: ?*const Config) ![]const LintDiagnostic {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenize(allocator, source); defer _lr.deinit(allocator); var tokens = _lr.tokens;
    var tree = try Parser.parse(allocator, source, tokens.slice());
    defer tree.deinit(allocator);
    var sem = try SemanticAnalyzer.analyze(allocator, &tree);
    defer sem.deinit(allocator);
    return linter.lint(allocator, &tree, &sem, config, .js);
}

fn lintWithInlineDisables(source: []const u8) ![]const LintDiagnostic {
    const allocator = testing.allocator;
    var _lr = try Lexer.tokenize(allocator, source); defer _lr.deinit(allocator); var tokens = _lr.tokens;
    var tree = try Parser.parse(allocator, source, tokens.slice());
    defer tree.deinit(allocator);
    var sem = try SemanticAnalyzer.analyze(allocator, &tree);
    defer sem.deinit(allocator);
    const raw = try linter.lint(allocator, &tree, &sem, null, .js);
    // filterByInlineDisables now takes ownership of `raw` — frees the
    // input slice + metadata of suppressed diagnostics.  Caller frees
    // only the returned slice via freeDiagnostics.
    var disables = InlineDisables.parse(allocator, source) catch InlineDisables.empty();
    defer disables.deinit();
    const line_starts = try ez.span.computeLineStarts(allocator, source);
    defer allocator.free(line_starts);
    return linter.filterByInlineDisables(allocator, raw, &disables, line_starts, source);
}

/// The CLI's path: directives come from the lexer's comment list.
fn lintFromComments(source: []const u8, language: ez.token.Language) ![]const LintDiagnostic {
    const allocator = testing.allocator;
    var lex = try Lexer.tokenizeWithOptions(allocator, source, language, true);
    defer lex.deinit(allocator);
    var tokens = lex.tokens;
    var tree = try Parser.parseWithOptions(allocator, source, tokens.slice(), .{ .language = language, .is_module = true, .emit_events = true });
    defer tree.deinit(allocator);
    var sem = try SemanticAnalyzer.analyze(allocator, &tree);
    defer sem.deinit(allocator);
    const raw = try linter.lint(allocator, &tree, &sem, null, language);
    var disables = try InlineDisables.parseFromComments(
        allocator,
        source,
        lex.comment_starts,
        lex.comment_ends,
        lex.comment_kinds,
        &tree,
    );
    defer disables.deinit();
    const line_starts = try ez.span.computeLineStarts(allocator, source);
    defer allocator.free(line_starts);
    return linter.filterByInlineDisables(allocator, raw, &disables, line_starts, source);
}

fn hasRule(diags: []const LintDiagnostic, rule: []const u8) bool {
    for (diags) |d| {
        if (std.mem.eql(u8, linter.rule_names[d.rule_index], rule)) return true;
    }
    return false;
}

// ── Severity override via Config ─────────────────────────────

test "config: rule turned off produces no diagnostic" {
    const allocator = testing.allocator;
    var config = Config.initDefault(allocator);
    defer config.deinit();
    try config.rule_severities.put(allocator, "no-debugger", .off);
    config.buildSeverityTable();

    const diags = try lintWithConfig("debugger;", &config);
    defer linter.freeDiagnostics(allocator, diags);
    try testing.expect(!hasRule(diags, "no-debugger"));
}

test "config: rule set to error still fires" {
    const allocator = testing.allocator;
    var config = Config.initDefault(allocator);
    defer config.deinit();
    try config.rule_severities.put(allocator, "no-debugger", .@"error");
    config.buildSeverityTable();

    const diags = try lintWithConfig("debugger;", &config);
    defer linter.freeDiagnostics(allocator, diags);
    try testing.expect(hasRule(diags, "no-debugger"));
}

test "config: multiple rules toggled off" {
    const allocator = testing.allocator;
    var config = Config.initDefault(allocator);
    defer config.deinit();
    try config.rule_severities.put(allocator, "no-debugger", .off);
    try config.rule_severities.put(allocator, "no-eval", .off);
    config.buildSeverityTable();

    const diags = try lintWithConfig("debugger; eval('x');", &config);
    defer linter.freeDiagnostics(allocator, diags);
    try testing.expect(!hasRule(diags, "no-debugger"));
    try testing.expect(!hasRule(diags, "no-eval"));
}

test "config: null config enables all rules with defaults" {
    const diags = try lintWithConfig("debugger;", null);
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expect(hasRule(diags, "no-debugger"));
}

// ── Inline disable directives ────────────────────────────────

test "inline disable: next-line suppresses diagnostic" {
    const diags = try lintWithInlineDisables(
        \\// ez-disable-next-line no-debugger
        \\debugger;
    );
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expect(!hasRule(diags, "no-debugger"));
}

test "inline disable: wrong rule name does not suppress" {
    const diags = try lintWithInlineDisables(
        \\// ez-disable-next-line no-eval
        \\debugger;
    );
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expect(hasRule(diags, "no-debugger"));
}

test "inline disable: block disable/enable range" {
    const diags = try lintWithInlineDisables(
        \\// ez-disable no-debugger
        \\debugger;
        \\debugger;
        \\// ez-enable no-debugger
        \\debugger;
    );
    defer linter.freeDiagnostics(testing.allocator, diags);

    var count: usize = 0;
    for (diags) |d| {
        if (std.mem.eql(u8, linter.rule_names[d.rule_index], "no-debugger")) count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "inline disable: disable all rules" {
    const diags = try lintWithInlineDisables(
        \\// ez-disable
        \\debugger;
        \\eval('x');
    );
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expect(!hasRule(diags, "no-debugger"));
    try testing.expect(!hasRule(diags, "no-eval"));
}

test "inline disable: in block comment" {
    const diags = try lintWithInlineDisables(
        \\/* ez-disable-next-line no-debugger */
        \\debugger;
    );
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expect(!hasRule(diags, "no-debugger"));
}

test "inline disable: inside string is not a directive" {
    const diags = try lintWithInlineDisables(
        \\let x = "// ez-disable-next-line no-debugger";
        \\debugger;
    );
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expect(hasRule(diags, "no-debugger"));
}

// ── ESLint comment directives ────────────────────────────────

fn countDebugger(source: []const u8) !usize {
    return countDebuggerAs(source, .js);
}

fn countDebuggerAs(source: []const u8, language: ez.token.Language) !usize {
    const diags = try lintFromComments(source, language);
    defer linter.freeDiagnostics(testing.allocator, diags);
    var count: usize = 0;
    for (diags) |d| {
        if (std.mem.eql(u8, linter.rule_names[d.rule_index], "no-debugger")) count += 1;
    }
    return count;
}

test "eslint comments: next line and same line" {
    try testing.expectEqual(@as(usize, 1), try countDebugger(
        \\// eslint-disable-next-line no-debugger
        \\debugger;
        \\debugger;
    ));
    try testing.expectEqual(@as(usize, 1), try countDebugger(
        \\debugger; // eslint-disable-line
        \\debugger;
    ));
}

test "eslint comments: disable and enable range" {
    try testing.expectEqual(@as(usize, 2), try countDebugger(
        \\debugger; /* eslint-disable no-debugger */
        \\debugger;
        \\/* eslint-enable */
        \\debugger;
    ));
}

test "eslint comments: rule configuration" {
    try testing.expectEqual(@as(usize, 0), try countDebugger(
        \\debugger;
        \\/* eslint no-debugger: off */
    ));

    const diags = try lintFromComments("/* eslint no-debugger: error */\ndebugger;", .js);
    defer linter.freeDiagnostics(testing.allocator, diags);
    for (diags) |d| {
        if (std.mem.eql(u8, linter.rule_names[d.rule_index], "no-debugger")) {
            return testing.expectEqual(.@"error", d.severity);
        }
    }
    return error.MissingDiagnostic;
}

test "eslint comments: JSX text is not a comment" {
    const texts = [_][]const u8{
        "const a = <p>/* eslint-disable */</p>;\ndebugger;",
        "const a = <p>\n// eslint-disable-next-line\n</p>; debugger;",
        "const a = <p>hi /* eslint no-debugger: off */ {x}</p>;\ndebugger;",
        "const a = <><b/> /* eslint-disable */ <b/></>;\ndebugger;",
    };
    for (texts) |source| {
        try testing.expectEqual(@as(usize, 1), try countDebuggerAs(source, .tsx));
        try testing.expectEqual(@as(usize, 1), try countDebuggerAs(source, .jsx));
    }
    // A comment in braces is a comment.
    try testing.expectEqual(@as(usize, 0), try countDebuggerAs(
        "const a = <p>{/* eslint-disable */}</p>;\ndebugger;",
        .tsx,
    ));
}

test "eslint comments: many on one line" {
    const source = "/* eslint-disable-line no-eval */ /* eslint-disable-next-line */ debugger; // eslint-disable-line";
    try testing.expectEqual(@as(usize, 0), try countDebugger(source));
}

// ── Config + inline disable combined ─────────────────────────

test "config off overrides everything" {
    const allocator = testing.allocator;
    var config = Config.initDefault(allocator);
    defer config.deinit();
    try config.rule_severities.put(allocator, "no-debugger", .off);
    config.buildSeverityTable();

    const raw = try lintWithConfig("debugger;", &config);
    defer allocator.free(raw);
    try testing.expect(!hasRule(raw, "no-debugger"));
}
