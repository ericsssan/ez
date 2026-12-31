//! Checks a config file before it is used, so that an entry ez would skip is
//! reported. An entry that is broken or mistyped is an error. An entry that is
//! valid ESLint but has no native version is a warning.

const std = @import("std");
const Allocator = std.mem.Allocator;
const linter = @import("linter.zig");
const RuleSeverity = @import("config.zig").RuleSeverity;
const eslint_compat = @import("eslint_compat.zig");
const eslint_rule_map = eslint_compat.eslint_rule_map;
const upstream = @import("upstream_rules.zig");
const no_unused_vars = @import("native/correctness/no_unused_vars.zig");

pub const Format = enum {
    /// `ez.config.json`
    ez,
    /// `.eslintrc.json`, read with `--eslint-compat`.
    eslintrc,
};

/// The findings for one config file. All strings live in `arena`.
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    /// The file the findings are about.
    path: []const u8 = "",
    /// Why the config cannot be used.
    failure: ?[]const u8 = null,
    warnings: std.ArrayList([]const u8) = .empty,
    /// False for the token and AST dumps, which run no rules and so do not
    /// check the names of rules, presets and categories.
    lint: bool = true,

    pub fn init(allocator: Allocator) Report {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
    }

    pub fn setPath(self: *Report, path: []const u8) !void {
        self.path = try printable(self.arena.allocator(), path);
    }

    pub fn fail(self: *Report, comptime fmt: []const u8, args: anytype) error{ InvalidConfig, OutOfMemory } {
        const a = self.arena.allocator();
        self.failure = try printable(a, try std.fmt.allocPrint(a, fmt, args));
        return error.InvalidConfig;
    }

    fn warn(self: *Report, comptime fmt: []const u8, args: anytype) !void {
        const a = self.arena.allocator();
        try self.warnings.append(a, try printable(a, try std.fmt.allocPrint(a, fmt, args)));
    }
};

/// Names from a config are printed to terminals and CI logs, so their control
/// characters are written out as escapes.
fn printable(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const byte = text[i];
        if (byte == '\n') {
            try out.appendSlice(arena, "\\n");
        } else if (byte < 0x20 or byte == 0x7f) {
            try out.print(arena, "\\x{x:0>2}", .{byte});
        } else if (byte == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) {
            i += 1;
            try out.print(arena, "\\u00{x:0>2}", .{text[i]});
        } else try out.append(arena, byte);
    }
    return out.items;
}

/// Returns `error.InvalidConfig` with `report.failure` set when `source`
/// cannot be used as a config.
pub fn check(allocator: Allocator, source: []const u8, format: Format, report: *Report) !void {
    const json = if (format == .eslintrc)
        try eslint_compat.normalizeEslintrc(allocator, source)
    else
        source;
    defer if (format == .eslintrc) allocator.free(json);

    var scanner = std.json.Scanner.initCompleteInput(allocator, json);
    defer scanner.deinit();
    var position: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&position);
    const parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{
        // ESLint takes the last of two equal keys.
        .duplicate_field_behavior = if (format == .eslintrc) .use_last else .@"error",
    }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return report.fail("invalid JSON at line {d}, column {d} ({s})", .{
            position.getLine(), position.getColumn(), @errorName(err),
        });
    };
    defer parsed.deinit();

    if (parsed.value != .object) return report.fail("the top level must be an object", .{});
    const root = parsed.value.object;

    for ([_][]const u8{ "settings", "languageOptions" }) |key| {
        if (root.get(key)) |value| {
            if (value != .object) return report.fail("\"{s}\" must be an object", .{key});
        }
    }
    if (!report.lint) return;

    if (root.get("rules")) |rules| try checkRules(rules, "rules", format, report);
    if (root.get("extends")) |value| try checkExtends(value, format, report);
    // The other keys have a different shape in `.eslintrc.json`, or are not read.
    if (format == .eslintrc) {
        if (root.get("overrides") != null) try report.warn("--eslint-compat does not apply \"overrides\"", .{});
        return;
    }
    if (root.get("categories")) |value| try checkCategories(value, report);
    for ([_][]const u8{ "include", "exclude" }) |key| {
        if (root.get(key)) |value| try checkStrings(value, key, report);
    }
    if (root.get("overrides")) |value| {
        if (value != .array) return report.fail("\"overrides\" must be an array", .{});
        for (value.array.items) |item| {
            if (item != .object) return report.fail("each entry of \"overrides\" must be an object", .{});
            if (item.object.get("files")) |files| try checkStrings(files, "overrides.files", report);
            if (item.object.get("rules")) |rules| try checkRules(rules, "overrides.rules", format, report);
        }
    }
}

fn checkStrings(value: std.json.Value, key: []const u8, report: *Report) !void {
    if (value == .array) {
        for (value.array.items) |item| {
            if (item != .string) break;
        } else return;
    }
    return report.fail("\"{s}\" must be an array of strings", .{key});
}

fn checkExtends(value: std.json.Value, format: Format, report: *Report) !void {
    if (value == .string) {
        try checkPreset(value.string, format, report);
        // `ez.config.json` presets are only read from an array.
        if (format == .ez and isEzPreset(value.string))
            try report.warn("\"extends\" is only applied as an array, such as [\"{s}\"]", .{value.string});
        return;
    }
    if (value == .array) {
        for (value.array.items) |item| {
            if (item != .string) break;
        } else {
            for (value.array.items) |item| try checkPreset(item.string, format, report);
            return;
        }
    }
    return report.fail("\"extends\" must be a string or an array of strings", .{});
}

fn isEzPreset(name: []const u8) bool {
    return std.mem.eql(u8, name, "recommended") or std.mem.eql(u8, name, "all") or
        std.mem.eql(u8, name, "strict");
}

/// Shareable configs are npm packages with any name, so only a name that is
/// close to one of ez's presets, or an unknown `eslint:` name, is a typo. `all`
/// is so short that other names, such as `ali`, are one edit away, so only
/// another case of it or a longer word counts.
fn checkPreset(name: []const u8, format: Format, report: *Report) !void {
    if (format == .ez and isEzPreset(name)) return;
    const recommended = std.mem.eql(u8, name, "eslint:recommended");
    if (recommended and format == .eslintrc) return;
    const mistyped = if (std.mem.startsWith(u8, name, "eslint:"))
        !recommended and !std.mem.eql(u8, name, "eslint:all")
    else
        format == .ez and (isClose(name, "recommended", 2) or isClose(name, "strict", 1) or
            std.ascii.eqlIgnoreCase(name, "all") or (name.len > "all".len and isClose(name, "all", 1)));
    if (mistyped) return report.fail("unknown preset '{s}' in \"extends\"", .{name});
    try report.warn("ez does not apply the preset '{s}'", .{name});
}

/// Whether `name` is at most `limit` single-character edits from `preset`.
fn isClose(name: []const u8, comptime preset: []const u8, limit: usize) bool {
    if (name.len > preset.len + limit or name.len + limit < preset.len) return false;
    var row: [preset.len + 1]usize = undefined;
    for (&row, 0..) |*cell, i| cell.* = i;
    for (name, 1..) |char, line| {
        var diagonal = row[0];
        row[0] = line;
        for (preset, 1..) |expected, i| {
            const above = row[i];
            row[i] = @min(above + 1, row[i - 1] + 1, diagonal + @intFromBool(char != expected));
            diagonal = above;
        }
    }
    return row[preset.len] <= limit;
}

fn checkCategories(value: std.json.Value, report: *Report) !void {
    if (value != .object) return report.fail("\"categories\" must be an object", .{});
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        if (std.meta.stringToEnum(@import("native/rule.zig").Category, name) == null)
            return report.fail("unknown category '{s}'", .{name});
        const severity = entry.value_ptr.*;
        if (severity != .string or RuleSeverity.fromString(severity.string) == null)
            return report.fail("invalid severity for category '{s}'", .{name});
    }
}

fn checkRules(value: std.json.Value, key: []const u8, format: Format, report: *Report) !void {
    if (value != .object) return report.fail("\"{s}\" must be an object", .{key});
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        const severity = (if (format == .eslintrc)
            eslint_compat.parseSeverityValue(entry.value_ptr.*)
        else
            parseSeverity(entry.value_ptr.*)) orelse
            return report.fail("invalid severity for rule '{s}'", .{name});
        try checkRuleName(name, severity != .off, format, report);
        if (std.mem.eql(u8, name, no_unused_vars.meta.name)) try checkUnusedVarsOptions(entry.value_ptr.*, format, report);
    }
}

/// As in ESLint, the options are checked even when the rule is off.
fn checkUnusedVarsOptions(value: std.json.Value, format: Format, report: *Report) !void {
    if (value != .array or value.array.items.len < 2) return;
    const name = no_unused_vars.meta.name;
    if (format == .eslintrc) return report.warn("--eslint-compat does not apply the options of '{s}'", .{name});
    const problem = no_unused_vars.optionProblem(value.array.items[1..]) orelse return;
    if (problem.option.len == 0) return report.fail("rule '{s}' {s}", .{ name, problem.text });
    return report.fail("option '{s}' of rule '{s}' {s}", .{ problem.option, name, problem.text });
}

fn parseSeverity(value: std.json.Value) ?RuleSeverity {
    return switch (value) {
        .string => |s| RuleSeverity.fromString(s),
        .integer => |n| if (n >= 0 and n <= 2) RuleSeverity.fromInt(n) else null,
        .array => |a| if (a.items.len > 0 and a.items[0] != .array) parseSeverity(a.items[0]) else null,
        else => null,
    };
}

fn isNative(name: []const u8) bool {
    for (linter.rule_names) |native| {
        if (std.mem.eql(u8, native, name)) return true;
    }
    return false;
}

/// A rule that is turned off is not warned about, but must still exist.
fn checkRuleName(name: []const u8, enabled: bool, format: Format, report: *Report) !void {
    if (format == .eslintrc) {
        if (eslint_rule_map.get(name)) |target| {
            // The map also names rules that ez does not have.
            if (isNative(target)) return;
        } else if (isNative(name)) {
            if (enabled) try report.warn("--eslint-compat does not apply the setting for '{s}'", .{name});
            return;
        }
    } else if (isNative(name)) return;

    const slash = std.mem.lastIndexOfScalar(u8, name, '/');
    if (slash) |i| {
        const plugin = name[0..i];
        const rule = name[i + 1 ..];
        const is_typescript = std.mem.eql(u8, plugin, "@typescript-eslint");
        // ez has rules of these plugins under their bare names. Its
        // `no-unused-vars` is the one of ESLint, which reports other variables.
        const is_other_rule = is_typescript and std.mem.eql(u8, rule, no_unused_vars.meta.name);
        if (!is_other_rule and (is_typescript or std.mem.eql(u8, plugin, "unicorn") or std.mem.eql(u8, plugin, "promise")) and isNative(rule)) {
            if (enabled) try report.warn("the setting for '{s}' is not applied; ez calls this rule '{s}'", .{ name, rule });
            return;
        }
        // The rules of other plugins are not known, so a typo cannot be told apart.
        if (is_typescript and !upstream.typescript.has(rule)) return report.fail("unknown rule '{s}'", .{name});
    } else if (!upstream.eslint.has(name) and !upstream.typescript.has(name) and
        !upstream.unicorn.has(name) and !upstream.promise.has(name))
    {
        return report.fail("unknown rule '{s}'", .{name});
    }
    if (enabled) try report.warn("rule '{s}' has no native version in ez and does not run", .{name});
}

// ── Tests ─────────────────────────────────────────────────────────

fn expectFailure(source: []const u8, expected: []const u8) !void {
    var report = Report.init(std.testing.allocator);
    defer report.deinit();
    try std.testing.expectError(error.InvalidConfig, check(std.testing.allocator, source, .ez, &report));
    try std.testing.expectEqualStrings(expected, report.failure.?);
}

fn expectWarnings(source: []const u8, format: Format, count: usize) !void {
    var report = Report.init(std.testing.allocator);
    defer report.deinit();
    try check(std.testing.allocator, source, format, &report);
    try std.testing.expectEqual(count, report.warnings.items.len);
}

test "broken entries are failures" {
    try expectFailure("{\n  not json", "invalid JSON at line 2, column 3 (SyntaxError)");
    try expectFailure("[]", "the top level must be an object");
    try expectFailure("{\"rules\":[]}", "\"rules\" must be an object");
    try expectFailure("{\"rules\":{\"no-debugger\":\"eror\"}}", "invalid severity for rule 'no-debugger'");
    try expectFailure("{\"rules\":{\"no-debugger\":3}}", "invalid severity for rule 'no-debugger'");
    try expectFailure("{\"rules\":{\"no-debugger\":[]}}", "invalid severity for rule 'no-debugger'");
    try expectFailure("{\"extends\":1}", "\"extends\" must be a string or an array of strings");
    try expectFailure("{\"extends\":[1]}", "\"extends\" must be a string or an array of strings");
    try expectFailure("{\"extends\":[\"recomended\"]}", "unknown preset 'recomended' in \"extends\"");
    try expectFailure("{\"categories\":{\"stlye\":\"off\"}}", "unknown category 'stlye'");
    try expectFailure("{\"categories\":{\"style\":\"of\"}}", "invalid severity for category 'style'");
    try expectFailure("{\"include\":\"src/**\"}", "\"include\" must be an array of strings");
    try expectFailure("{\"exclude\":[1]}", "\"exclude\" must be an array of strings");
    try expectFailure("{\"overrides\":{}}", "\"overrides\" must be an array");
    try expectFailure("{\"overrides\":[{\"rules\":{\"eqeqe\":\"off\"}}]}", "unknown rule 'eqeqe'");
    try expectFailure("{\"languageOptions\":1}", "\"languageOptions\" must be an object");
}

test "mistyped rule names are failures, even when turned off" {
    try expectFailure("{\"rules\":{\"no-debuger\":\"error\"}}", "unknown rule 'no-debuger'");
    try expectFailure("{\"rules\":{\"no-debuger\":\"off\"}}", "unknown rule 'no-debuger'");
    try expectFailure(
        "{\"rules\":{\"@typescript-eslint/no-explict-any\":2}}",
        "unknown rule '@typescript-eslint/no-explict-any'",
    );
}

test "ESLint entries without a native version are warnings" {
    try expectWarnings(
        \\{"extends":["recommended","eslint:recommended"],
        \\ "rules":{"indent":["error",2],"valid-jsdoc":1,"react/jsx-key":"error",
        \\  "@typescript-eslint/naming-convention":"error",
        \\  "@typescript-eslint/no-explicit-any":"error",
        \\  "linebreak-style":"off","no-debugger":["warn"]}}
    , .ez, 6);
    try expectWarnings(
        \\{"extends":"airbnb","rules":{"@typescript-eslint/no-explicit-any":"error","indent":2}}
    , .eslintrc, 2);
}

test "unicorn and promise rules without a native version are warnings" {
    for ([_]Format{ .ez, .eslintrc }) |format| {
        try expectWarnings("{\"rules\":{\"prefer-at\":2,\"always-return\":2,\"regex-shorthand\":2}}", format, 3);
    }
}

test "rules of the compat map without a native version are warnings" {
    try expectWarnings(
        \\{"rules":{"no-unreachable":2,"getter-return":2,"no-dupe-else-if":2,
        \\  "no-inner-declarations":2,"no-irregular-whitespace":2,"no-mixed-spaces-and-tabs":2,
        \\  "no-useless-escape":2,"prefer-const":2,"no-else-return":2,"prefer-template":2,
        \\  "no-unnecessary-type-assertion":2,"prefer-interface":2,
        \\  "@typescript-eslint/no-unnecessary-type-assertion":2,
        \\  "@typescript-eslint/prefer-interface":2}}
    , .eslintrc, 14);
    try expectWarnings("{\"rules\":{\"prefer-const\":\"off\",\"no-constant-binary-expression\":2}}", .eslintrc, 0);
}

test "presets of shareable configs are warnings" {
    for ([_]Format{ .ez, .eslintrc }) |format| {
        try expectWarnings(
            \\{"extends":["prettier","airbnb","next/core-web-vitals","standard","xo","alloy",
            \\  "eslint-config-google","plugin:react/recommended","eslint:all","ali","al"]}
        , format, 11);
        try expectWarnings("{\"extends\":\"prettier\"}", format, 1);
    }
    try expectWarnings("{\"extends\":\"recommended\"}", .ez, 1);
    try expectWarnings("{\"extends\":\"eslint:recommended\"}", .eslintrc, 0);
}

test "mistyped presets are failures" {
    for ([_]Format{ .ez, .eslintrc }) |format| {
        for ([_][]const u8{ "eslint:recomended", "eslint:strict", "eslint:Recommended" }) |name| {
            var report = Report.init(std.testing.allocator);
            defer report.deinit();
            const source = try std.fmt.allocPrint(std.testing.allocator, "{{\"extends\":\"{s}\"}}", .{name});
            defer std.testing.allocator.free(source);
            try std.testing.expectError(error.InvalidConfig, check(std.testing.allocator, source, format, &report));
        }
    }
    for ([_][]const u8{ "recomended", "Recommended", "All", "alll", "stict" }) |name| {
        var report = Report.init(std.testing.allocator);
        defer report.deinit();
        try std.testing.expectError(error.InvalidConfig, checkPreset(name, .ez, &report));
    }
}

test ".eslintrc.json is read as ESLint reads it" {
    try expectWarnings(
        "\xef\xbb\xbf// comment\n{ /* block */ \"rules\": {\"no-debugger\": \"ERROR\", \"eqeqeq\": \"Off\",\n" ++
            "\"no-var\": 2.0, \"no-var\": [\"Warn\"]} } // end",
        .eslintrc,
        0,
    );
    try expectWarnings("{\"overrides\":[]}", .eslintrc, 1);
}

test "a dump does not check rule names" {
    var report = Report.init(std.testing.allocator);
    defer report.deinit();
    report.lint = false;
    try check(std.testing.allocator, "{\"rules\":{\"no-debuger\":2},\"extends\":[\"recomended\"]}", .ez, &report);
    try std.testing.expectError(error.InvalidConfig, check(std.testing.allocator, "{", .ez, &report));
}

test "control characters in names are escaped" {
    try expectFailure(
        "{\"rules\":{\"\\u001b[2J\\n::error::x\\u009b\":2}}",
        "unknown rule '\\x1b[2J\\n::error::x\\u009b'",
    );
}

test "a plugin rule ez has under its bare name says so" {
    var report = Report.init(std.testing.allocator);
    defer report.deinit();
    try check(std.testing.allocator, "{\"rules\":{\"promise/avoid-new\":2}}", .ez, &report);
    try std.testing.expectEqualStrings(
        "the setting for 'promise/avoid-new' is not applied; ez calls this rule 'avoid-new'",
        report.warnings.items[0],
    );
}

test "the options of no-unused-vars" {
    for ([_][]const u8{
        "\"error\"",
        "[\"error\"]",
        "[\"error\",\"local\"]",
        "[\"error\",{}]",
        \\["warn",{"vars":"all","args":"none","caughtErrors":"none","ignoreRestSiblings":true,
        \\  "varsIgnorePattern":"^_","argsIgnorePattern":"^(?!used)","caughtErrorsIgnorePattern":"",
        \\  "destructuredArrayIgnorePattern":"^_","ignoreClassWithStaticInitBlock":true,
        \\  "ignoreUsingDeclarations":true,"reportUsedIgnorePattern":true}]
        ,
    }) |entry| {
        const source = try std.fmt.allocPrint(std.testing.allocator, "{{\"rules\":{{\"no-unused-vars\":{s}}}}}", .{entry});
        defer std.testing.allocator.free(source);
        try expectWarnings(source, .ez, 0);
    }
    try expectFailure("{\"rules\":{\"no-unused-vars\":[2,\"some\"]}}", "rule 'no-unused-vars' takes \"all\", \"local\" or an object");
    try expectFailure("{\"rules\":{\"no-unused-vars\":[2,{\"arg\":\"all\"}]}}", "option 'arg' of rule 'no-unused-vars' is not an option of this rule");
    try expectFailure("{\"rules\":{\"no-unused-vars\":[0,{\"args\":\"some\"}]}}", "option 'args' of rule 'no-unused-vars' has an unknown value");
    try expectFailure("{\"rules\":{\"no-unused-vars\":[2,{\"ignoreRestSiblings\":1}]}}", "option 'ignoreRestSiblings' of rule 'no-unused-vars' must be true or false");
    try expectWarnings("{\"rules\":{\"no-unused-vars\":[2,{\"args\":\"all\"}]}}", .eslintrc, 1);
}

test "the no-unused-vars of typescript-eslint has no native version" {
    for ([_]Format{ .ez, .eslintrc }) |format| {
        var report = Report.init(std.testing.allocator);
        defer report.deinit();
        try check(std.testing.allocator, "{\"rules\":{\"@typescript-eslint/no-unused-vars\":2}}", format, &report);
        try std.testing.expectEqualStrings(
            "rule '@typescript-eslint/no-unused-vars' has no native version in ez and does not run",
            report.warnings.items[0],
        );
    }
}
