//! Checks a config file before it is used, so that an entry ez would skip is
//! reported. An entry that is broken or mistyped is an error. An entry that is
//! valid ESLint but has no native version is a warning.

const std = @import("std");
const Allocator = std.mem.Allocator;
const linter = @import("linter.zig");
const RuleSeverity = @import("config.zig").RuleSeverity;
const eslint_rule_map = @import("eslint_compat.zig").eslint_rule_map;
const upstream = @import("upstream_rules.zig");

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

    pub fn init(allocator: Allocator) Report {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
    }

    pub fn setPath(self: *Report, path: []const u8) !void {
        self.path = try self.arena.allocator().dupe(u8, path);
    }

    pub fn fail(self: *Report, comptime fmt: []const u8, args: anytype) error{ InvalidConfig, OutOfMemory } {
        self.failure = try std.fmt.allocPrint(self.arena.allocator(), fmt, args);
        return error.InvalidConfig;
    }

    fn warn(self: *Report, comptime fmt: []const u8, args: anytype) !void {
        const a = self.arena.allocator();
        try self.warnings.append(a, try std.fmt.allocPrint(a, fmt, args));
    }
};

/// Returns `error.InvalidConfig` with `report.failure` set when `source`
/// cannot be used as a config.
pub fn check(allocator: Allocator, source: []const u8, format: Format, report: *Report) !void {
    var scanner = std.json.Scanner.initCompleteInput(allocator, source);
    defer scanner.deinit();
    var position: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&position);
    const parsed = std.json.parseFromTokenSource(std.json.Value, allocator, &scanner, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return report.fail("invalid JSON at line {d}, column {d} ({s})", .{
            position.getLine(), position.getColumn(), @errorName(err),
        });
    };
    defer parsed.deinit();

    if (parsed.value != .object) return report.fail("the top level must be an object", .{});
    const root = parsed.value.object;

    if (root.get("rules")) |rules| try checkRules(rules, "rules", format, report);
    for ([_][]const u8{ "settings", "languageOptions" }) |key| {
        if (root.get(key)) |value| {
            if (value != .object) return report.fail("\"{s}\" must be an object", .{key});
        }
    }
    // The other keys have a different shape in `.eslintrc.json`, or are not read.
    if (format == .eslintrc) return;

    if (root.get("extends")) |value| try checkExtends(value, report);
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

fn checkExtends(value: std.json.Value, report: *Report) !void {
    try checkStrings(value, "extends", report);
    for (value.array.items) |item| {
        const name = item.string;
        if (std.mem.eql(u8, name, "recommended") or std.mem.eql(u8, name, "all") or
            std.mem.eql(u8, name, "strict")) continue;
        if (std.mem.startsWith(u8, name, "eslint:") or std.mem.startsWith(u8, name, "plugin:")) {
            try report.warn("ez does not apply the ESLint preset '{s}'", .{name});
            continue;
        }
        return report.fail("unknown preset '{s}' in \"extends\"", .{name});
    }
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
        const severity = parseSeverity(entry.value_ptr.*) orelse
            return report.fail("invalid severity for rule '{s}'", .{name});
        try checkRuleName(name, severity != .off, format, report);
    }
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
        if (eslint_rule_map.has(name)) return;
        if (isNative(name)) {
            if (enabled) try report.warn("--eslint-compat does not apply the setting for '{s}'", .{name});
            return;
        }
    } else if (isNative(name)) return;

    const slash = std.mem.lastIndexOfScalar(u8, name, '/');
    if (slash) |i| {
        const plugin = name[0..i];
        const rule = name[i + 1 ..];
        const is_typescript = std.mem.eql(u8, plugin, "@typescript-eslint");
        // ez has the rules of these two plugins under their bare names.
        if ((is_typescript or std.mem.eql(u8, plugin, "unicorn")) and isNative(rule)) {
            if (enabled) try report.warn("the setting for '{s}' is not applied; ez calls this rule '{s}'", .{ name, rule });
            return;
        }
        // The rules of other plugins are not known, so a typo cannot be told apart.
        if (is_typescript and !upstream.typescript.has(rule)) return report.fail("unknown rule '{s}'", .{name});
    } else if (!upstream.eslint.has(name) and !upstream.typescript.has(name)) {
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
    try expectFailure("{\"extends\":\"recommended\"}", "\"extends\" must be an array of strings");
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
    , .eslintrc, 1);
}
