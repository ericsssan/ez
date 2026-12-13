//! JSON form of lint output (`--lint --format=json`).
//!
//! Each diagnostic is one JSON object on its own line while per-file output
//! is collected; `writeArray` joins them into a single array at the end so
//! the parallel runners need no knowledge of array framing.

const std = @import("std");

/// Write `s` as a JSON string literal, quotes included.
pub fn writeString(writer: anytype, s: []const u8) !void {
    try writer.writeAll("\"");
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f => try writer.print("\\u{x:0>4}", .{c}),
            else => try writer.writeByte(c),
        }
    }
    try writer.writeAll("\"");
}

/// One diagnostic object, no trailing newline. `rule` is null for parse
/// errors, `message` is null for lint diagnostics (the rule name says it).
pub fn writeDiagnostic(
    writer: anytype,
    file_path: []const u8,
    line: usize,
    column: usize,
    severity: []const u8,
    rule: ?[]const u8,
    message: ?[]const u8,
) !void {
    try writer.writeAll("{\"file\":");
    try writeString(writer, file_path);
    try writer.print(",\"line\":{d},\"column\":{d},\"severity\":", .{ line, column });
    try writeString(writer, severity);
    try writer.writeAll(",\"rule\":");
    if (rule) |r| try writeString(writer, r) else try writer.writeAll("null");
    try writer.writeAll(",\"message\":");
    if (message) |m| try writeString(writer, m) else try writer.writeAll("null");
    try writer.writeAll("}");
}

/// `writeDiagnostic` plus a newline, into an arena-backed buffer.
pub fn appendDiagnostic(
    buf: *std.ArrayList(u8),
    arena: std.mem.Allocator,
    file_path: []const u8,
    line: usize,
    column: usize,
    severity: []const u8,
    rule: ?[]const u8,
    message: ?[]const u8,
) !void {
    var aw: std.Io.Writer.Allocating = .fromArrayList(arena, buf);
    defer buf.* = aw.toArrayList();
    try writeDiagnostic(&aw.writer, file_path, line, column, severity, rule, message);
    try aw.writer.writeByte('\n');
}

/// Join per-file outputs (one object per line) into a JSON array. Lines
/// that are not objects are the runners' plain-text file errors ("x: error:
/// could not read file"); they become objects with only a message.
pub fn writeArray(outputs: []const []const u8, writer: anytype) !void {
    try writer.writeAll("[");
    var first = true;
    for (outputs) |out| {
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (!first) try writer.writeAll(",");
            first = false;
            try writer.writeAll("\n  ");
            if (line[0] == '{') {
                try writer.writeAll(line);
            } else {
                try writer.writeAll("{\"file\":null,\"line\":null,\"column\":null,\"severity\":\"error\",\"rule\":null,\"message\":");
                try writeString(writer, line);
                try writer.writeAll("}");
            }
        }
    }
    try writer.writeAll(if (first) "]\n" else "\n]\n");
}

test "writeArray joins objects and wraps text errors" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeArray(&.{ "{\"a\":1}\n", "", "x.js: error: bad \"q\"\n" }, &w);
    try std.testing.expectEqualStrings(
        "[\n  {\"a\":1},\n  {\"file\":null,\"line\":null,\"column\":null,\"severity\":\"error\",\"rule\":null,\"message\":\"x.js: error: bad \\\"q\\\"\"}\n]\n",
        w.buffered(),
    );
    w = .fixed(&buf);
    try writeArray(&.{}, &w);
    try std.testing.expectEqualStrings("[]\n", w.buffered());
}

test "writeDiagnostic escapes strings" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeDiagnostic(&w, "a\\b.js", 2, 3, "error", "no-var", null);
    try std.testing.expectEqualStrings(
        "{\"file\":\"a\\\\b.js\",\"line\":2,\"column\":3,\"severity\":\"error\",\"rule\":\"no-var\",\"message\":null}",
        w.buffered(),
    );
}
