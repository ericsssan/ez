//! Prints lint diagnostics as text or JSON, with ESLint's message texts.

const std = @import("std");
const json_diag = @import("json_diag.zig");
const templates = @import("message_templates");
const linter = @import("../linter/linter.zig");
const lint_context = @import("../linter/lint_context.zig");
const LintDiagnostic = lint_context.LintDiagnostic;
const Diagnostic = @import("es_parser").diagnostic.Diagnostic;
const Position = @import("../column_index.zig").ColumnIndex.Position;

/// The templates of each rule, by rule index.
const rule_messages: [linter.rule_names.len][]const templates.Message = blk: {
    @setEvalBranchQuota(1_000_000);
    var all: [linter.rule_names.len][]const templates.Message = undefined;
    for (linter.rule_names, &all) |rule, *messages| messages.* = templates.by_rule.get(rule) orelse &.{};
    break :blk all;
};

/// Write one diagnostic without a trailing newline: a JSON object, or
/// "file:line:col: severity: message (rule)". A diagnostic without a message
/// text is "file:line:col: severity(rule)", and its JSON message is null.
pub fn write(
    writer: *std.Io.Writer,
    diag: *const LintDiagnostic,
    position: Position,
    file_path: []const u8,
    json: bool,
) std.Io.Writer.Error!void {
    const rule = if (diag.rule_index < linter.rule_names.len) linter.rule_names[diag.rule_index] else "unknown";
    const severity = @tagName(diag.severity);
    var message = Message.of(diag);
    if (json) {
        try json_diag.writeUpToMessage(writer, file_path, position.line + 1, position.column + 1, severity, rule);
        if (message) |*m| {
            try writer.writeByte('"');
            while (m.next()) |part| try json_diag.writeStringPart(writer, part);
            try writer.writeByte('"');
        } else try writer.writeAll("null");
        return writer.writeByte('}');
    }
    try writer.print("{f}:{d}:{d}: {s}", .{ escaped(file_path), position.line + 1, position.column + 1, severity });
    if (message) |*m| {
        try writer.writeAll(": ");
        var escaper: Escaper = .{ .writer = writer };
        while (m.next()) |part| try escaper.write(part);
        try escaper.finish();
        try writer.writeByte(' ');
    }
    try writer.print("({s})", .{rule});
}

pub const ProblemCount = struct { errors: u32 = 0, warnings: u32 = 0 };

/// Count what the parser reported. It also gives warnings, as for `module Foo {}`
/// in TypeScript, and those do not fail a run.
pub fn countParseProblems(problems: []const Diagnostic) ProblemCount {
    var count: ProblemCount = .{};
    for (problems) |problem| switch (problem.severity) {
        .@"error" => count.errors += 1,
        .warning => count.warnings += 1,
        else => {},
    };
    return count;
}

/// Write one parse error as "file:line:col: severity: message" and a newline.
pub fn writeParseError(writer: *std.Io.Writer, err: *const Diagnostic, position: Position, file_path: []const u8) std.Io.Writer.Error!void {
    try writer.print("{f}:{d}:{d}: {s}: {f}\n", .{
        escaped(file_path), position.line + 1, position.column + 1, @tagName(err.severity), escaped(err.message),
    });
}

/// A path, a name or source text for a line of text output. Print it with `{f}`.
pub fn escaped(text: []const u8) std.fmt.Alt([]const u8, writeEscaped) {
    return .{ .data = text };
}

fn writeEscaped(text: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var escaper: Escaper = .{ .writer = writer };
    try escaper.write(text);
    try escaper.finish();
}

/// `write` plus a newline, into an arena-backed buffer. On error the buffer
/// is cut back to its previous length.
pub fn append(
    buf: *std.ArrayList(u8),
    arena: std.mem.Allocator,
    diag: *const LintDiagnostic,
    position: Position,
    file_path: []const u8,
    json: bool,
) void {
    const start = buf.items.len;
    var aw: std.Io.Writer.Allocating = .fromArrayList(arena, buf);
    defer buf.* = aw.toArrayList();
    write(&aw.writer, diag, position, file_path, json) catch return aw.shrinkRetainingCapacity(start);
    aw.writer.writeByte('\n') catch aw.shrinkRetainingCapacity(start);
}

/// `writeParseError` into an arena-backed buffer, cut back on error as in `append`.
pub fn appendParseError(buf: *std.ArrayList(u8), arena: std.mem.Allocator, err: *const Diagnostic, position: Position, file_path: []const u8) void {
    const start = buf.items.len;
    var aw: std.Io.Writer.Allocating = .fromArrayList(arena, buf);
    defer buf.* = aw.toArrayList();
    writeParseError(&aw.writer, err, position, file_path) catch aw.shrinkRetainingCapacity(start);
}

/// A template and its data, read as a series of text parts.
const Message = struct {
    rest: []const u8,
    data: []const lint_context.MessageDataEntry,
    /// The placeholder that follows the last part returned.
    key: ?[]const u8 = null,

    /// Null when the message has no template or lacks the data for it.
    fn of(diag: *const LintDiagnostic) ?Message {
        const id = diag.message_id orelse return null;
        if (diag.rule_index >= rule_messages.len) return null;
        const template = for (rule_messages[diag.rule_index]) |m| {
            if (std.mem.eql(u8, m.id, id)) break m.template;
        } else return null;
        const message: Message = .{ .rest = template, .data = diag.message_data orelse &.{} };
        var check = message;
        while (check.next()) |_| {
            if (check.key) |key| if (check.value(key) == null) return null;
        }
        return message;
    }

    fn next(self: *Message) ?[]const u8 {
        if (self.key) |key| {
            self.key = null;
            return self.value(key) orelse "";
        }
        if (self.rest.len == 0) return null;
        const text = self.rest;
        self.rest = "";
        // The inner braces count: `{{{length}}}` is a placeholder in braces.
        const close = std.mem.find(u8, text, "}}") orelse return text;
        const open = std.mem.findLast(u8, text[0..close], "{{") orelse return text;
        self.key = std.mem.trim(u8, text[open + 2 .. close], " ");
        self.rest = text[close + 2 ..];
        return text[0..open];
    }

    fn value(self: *const Message, key: []const u8) ?[]const u8 {
        for (self.data) |entry| if (std.mem.eql(u8, entry.key, key)) return entry.val;
        return null;
    }
};

/// Escapes what `escapeHumanOutput` in js/native-message.js escapes: control
/// characters, line separators, text direction characters, zero-width spaces
/// and joiners, and the `::` and `##` that start a command in a CI log.
/// Bytes that are not UTF-8 become U+FFFD.
const Escaper = struct {
    writer: *std.Io.Writer,
    /// A `:` or `#` not written yet, as the next part may start with another.
    held: ?u8 = null,

    fn write(self: *Escaper, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (self.held) |held| {
                self.held = null;
                if (c == held) {
                    try self.writer.print("\\x{x}\\x{x}", .{ c, c });
                    i += 1;
                    continue;
                }
                try self.writer.writeByte(held);
            }
            const plain = for (text[i..], 0..) |b, n| {
                if (b < 0x20 or b >= 0x7f or b == ':' or b == '#') break n;
            } else text.len - i;
            if (plain > 0) {
                try self.writer.writeAll(text[i..][0..plain]);
                i += plain;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            const char = text[i..@min(i + len, text.len)];
            if (len == 0 or char.len < len or !std.unicode.utf8ValidateSlice(char)) {
                try self.writer.writeAll("\u{fffd}");
                i += 1;
                continue;
            }
            const code = std.unicode.utf8Decode(char) catch unreachable;
            switch (code) {
                ':', '#' => self.held = c,
                '\n' => try self.writer.writeAll("\\n"),
                '\r' => try self.writer.writeAll("\\r"),
                '\t' => try self.writer.writeAll("\\t"),
                0...8, 11, 12, 14...0x1f, 0x7f...0x9f => try self.writer.print("\\u{x:0>4}", .{code}),
                0x61c, 0x200b...0x200f, 0x2028...0x202e, 0x2060, 0x2066...0x2069, 0xfeff => try self.writer.print("\\u{x:0>4}", .{code}),
                else => try self.writer.writeAll(char),
            }
            i += len;
        }
    }

    fn finish(self: *Escaper) !void {
        if (self.held) |held| try self.writer.writeByte(held);
        self.held = null;
    }
};

fn ruleIndex(name: []const u8) u16 {
    for (linter.rule_names, 0..) |rule, i| if (std.mem.eql(u8, rule, name)) return @intCast(i);
    unreachable;
}

fn expectOutput(diag: LintDiagnostic, text: []const u8, json_message: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    append(&buf, std.testing.allocator, &diag, .{ .line = 1, .column = 2 }, "a.js", false);
    append(&buf, std.testing.allocator, &diag, .{ .line = 1, .column = 2 }, "a.js", true);
    const expected = try std.fmt.allocPrint(std.testing.allocator,
        \\a.js:2:3: warning{s}
        \\{{"file":"a.js","line":2,"column":3,"severity":"warning","rule":"{s}","message":{s}}}
        \\
    , .{ text, linter.rule_names[diag.rule_index], json_message });
    defer std.testing.allocator.free(expected);
    try std.testing.expectEqualStrings(expected, buf.items);
}

fn unusedVar(name: []const u8, data: *[3]lint_context.MessageDataEntry) LintDiagnostic {
    data.* = .{
        .{ .key = "varName", .val = name },
        .{ .key = "action", .val = "defined" },
        .{ .key = "additional", .val = "" },
    };
    return .{
        .rule_index = ruleIndex("no-unused-vars"),
        .span = .{ .start = 0, .end = 1 },
        .severity = .warning,
        .message_id = "unusedVar",
        .message_data = data,
    };
}

test "a message is printed with its data" {
    var data: [3]lint_context.MessageDataEntry = undefined;
    try expectOutput(
        unusedVar("{{action}}", &data),
        ": '{{action}}' is defined but never used. (no-unused-vars)",
        "\"'{{action}}' is defined but never used.\"",
    );
}

test "a placeholder in braces keeps the outer braces" {
    try expectOutput(.{
        .rule_index = ruleIndex("no-regex-spaces"),
        .span = .{ .start = 0, .end = 1 },
        .severity = .warning,
        .message_id = "multipleSpaces",
        .message_data = &.{.{ .key = "length", .val = "2" }},
    }, ": Spaces are hard to count. Use {2}. (no-regex-spaces)", "\"Spaces are hard to count. Use {2}.\"");
}

test "text output escapes what could break a line or a terminal" {
    var data: [3]lint_context.MessageDataEntry = undefined;
    try expectOutput(
        unusedVar("a\n\r\t\x1b[31m\x7f\u{85}é::b:::##c#", &data),
        ": 'a\\n\\r\\t\\u001b[31m\\u007f\\u0085é\\x3a\\x3ab\\x3a\\x3a:\\x23\\x23c#' is defined but never used. (no-unused-vars)",
        "\"'a\\n\\r\\t\\u001b[31m\\u007f\u{85}é::b:::##c#' is defined but never used.\"",
    );
}

test "text output escapes invisible and direction characters" {
    var data: [3]lint_context.MessageDataEntry = undefined;
    const name = "\u{61c}\u{200b}\u{200f}\u{2027}\u{2028}\u{202e}\u{202f}\u{2060}\u{2066}\u{2069}\u{feff}";
    try expectOutput(
        unusedVar(name, &data),
        ": '\\u061c\\u200b\\u200f\u{2027}\\u2028\\u202e\u{202f}\\u2060\\u2066\\u2069\\ufeff' is defined but never used. (no-unused-vars)",
        "\"'" ++ name ++ "' is defined but never used.\"",
    );
}

test "a path is escaped in text output and an ordinary one is unchanged" {
    var data: [3]lint_context.MessageDataEntry = undefined;
    const diag = unusedVar("a", &data);
    for ([_][2][]const u8{
        .{ "a\nb\x1b.js", "a\\nb\\u001b.js" },
        .{ "./my files/é (1)-名.js", "./my files/é (1)-名.js" },
        .{ "C:\\a#b.js", "C:\\a#b.js" },
    }) |case| {
        var buf: [256]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try write(&w, &diag, .{ .line = 0, .column = 0 }, case[0], false);
        try std.testing.expectStringStartsWith(w.buffered(), case[1]);
        try std.testing.expectStringStartsWith(w.buffered()[case[1].len..], ":1:1: warning: ");
    }
}

test "a name that is not UTF-8 keeps both outputs valid" {
    var data: [3]lint_context.MessageDataEntry = undefined;
    try expectOutput(
        unusedVar("a\xff\xc3", &data),
        ": 'a\u{fffd}\u{fffd}' is defined but never used. (no-unused-vars)",
        "\"'a\\ufffd\\ufffd' is defined but never used.\"",
    );
}

test "without a template or its data only the rule name is printed" {
    var data: [3]lint_context.MessageDataEntry = undefined;
    var diag = unusedVar("a", &data);
    diag.message_data = data[0..2];
    try expectOutput(diag, "(no-unused-vars)", "null");
    diag.message_data = null;
    try expectOutput(diag, "(no-unused-vars)", "null");
    diag.message_id = "other";
    try expectOutput(diag, "(no-unused-vars)", "null");
    diag.message_id = null;
    try expectOutput(diag, "(no-unused-vars)", "null");
}

test "every native rule has templates or is listed as an exception" {
    for (linter.rule_names) |rule| {
        const listed = for (templates.rules_without_templates) |name| {
            if (std.mem.eql(u8, name, rule)) break true;
        } else false;
        if (templates.by_rule.has(rule) == listed) {
            std.debug.print("{s}: has a template: {}, is an exception: {}\n", .{ rule, !listed, listed });
            return error.TestUnexpectedResult;
        }
    }
    for (templates.rules_without_templates) |name| _ = ruleIndex(name);
}
