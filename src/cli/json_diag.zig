//! JSON form of lint output (`--lint --format=json`).
//!
//! Each diagnostic is one JSON object on its own line while per-file output
//! is collected; `writeArray` joins them into a single array at the end so
//! the parallel runners need no knowledge of array framing.

const std = @import("std");

/// Write `s` as a JSON string literal, quotes included. Bytes that are not
/// valid UTF-8 (possible in file paths) become U+FFFD so the output stays
/// valid JSON.
pub fn writeString(writer: anytype, s: []const u8) !void {
    try writer.writeAll("\"");
    try writeStringPart(writer, s);
    try writer.writeAll("\"");
}

/// The escaped text of a string literal, without the quotes.
pub fn writeStringPart(writer: anytype, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const plain = for (s[i..], 0..) |b, n| {
            if (b < 0x20 or b >= 0x7f or b == '"' or b == '\\') break n;
        } else s.len - i;
        try writer.writeAll(s[i..][0..plain]);
        i += plain;
        if (i == s.len) break;
        const c = s[i];
        if (c >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
                try writer.writeAll("\\ufffd");
                i += 1;
            } else {
                try writer.writeAll(s[i .. i + n]);
                i += n;
            }
            continue;
        }
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0...8, 11, 12, 14...0x1f, 0x7f => try writer.print("\\u{x:0>4}", .{c}),
            else => try writer.writeByte(c),
        }
        i += 1;
    }
}

/// One diagnostic object, no trailing newline. `rule` is null for parse errors.
pub fn writeDiagnostic(
    writer: anytype,
    file_path: []const u8,
    line: usize,
    column: usize,
    severity: []const u8,
    rule: ?[]const u8,
    message: ?[]const u8,
) !void {
    try writeUpToMessage(writer, file_path, line, column, severity, rule);
    if (message) |m| try writeString(writer, m) else try writer.writeAll("null");
    try writer.writeAll("}");
}

/// The start of a diagnostic object. The caller writes the message and the
/// closing brace.
pub fn writeUpToMessage(
    writer: anytype,
    file_path: []const u8,
    line: usize,
    column: usize,
    severity: []const u8,
    rule: ?[]const u8,
) !void {
    try writer.writeAll("{\"file\":");
    try writeString(writer, file_path);
    try writer.print(",\"line\":{d},\"column\":{d},\"severity\":", .{ line, column });
    try writeString(writer, severity);
    try writer.writeAll(",\"rule\":");
    if (rule) |r| try writeString(writer, r) else try writer.writeAll("null");
    try writer.writeAll(",\"message\":");
}

/// `writeDiagnostic` plus a newline, into an arena-backed buffer. On error
/// the buffer is cut back to its previous length so no half-written object
/// is left behind.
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
    const start = buf.items.len;
    var aw: std.Io.Writer.Allocating = .fromArrayList(arena, buf);
    defer buf.* = aw.toArrayList();
    errdefer aw.shrinkRetainingCapacity(start);
    try writeDiagnostic(&aw.writer, file_path, line, column, severity, rule, message);
    try aw.writer.writeByte('\n');
}

/// The JSON array for a run that only hit a file-level error, such as a
/// single file that could not be read.
pub fn writeFileError(writer: anytype, file_path: []const u8, message: []const u8) !void {
    try writer.writeAll("[\n  ");
    try writeFileProblem(writer, file_path, .@"error", message);
    try writer.writeAll("\n]\n");
}

pub const FileSeverity = enum { @"error", warning };

pub fn writeFileProblem(writer: anytype, file_path: []const u8, severity: FileSeverity, message: []const u8) !void {
    try writer.writeAll("{\"file\":");
    try writeString(writer, file_path);
    try writer.print(",\"line\":null,\"column\":null,\"severity\":\"{t}\",\"rule\":null,\"message\":", .{severity});
    try writeString(writer, message);
    try writer.writeAll("}");
}

/// One per-file output for `writeArray`.
pub const Output = struct {
    file_path: []const u8,
    text: []const u8,
    /// True when `text` is lines from `appendDiagnostic`; otherwise it is a
    /// runner's plain-text file problem ("x: error: could not read file"),
    /// which is escaped into an object with only file and message.
    is_json: bool,
    /// Of a plain-text file problem.
    severity: FileSeverity = .@"error",
};

/// Join per-file outputs into one JSON array.
pub fn writeArray(outputs: []const Output, writer: anytype) !void {
    try writer.writeAll("[");
    var first = true;
    for (outputs) |out| {
        var it = std.mem.splitScalar(u8, out.text, '\n');
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (!first) try writer.writeAll(",");
            first = false;
            try writer.writeAll("\n  ");
            if (out.is_json) {
                try writer.writeAll(line);
            } else {
                // Text problems read "<escaped path>: <severity>: <message>"; the path
                // is already in "file", so keep only the message.
                const separator = if (out.severity == .warning) ": warning: " else ": error: ";
                const start = if (std.mem.findLast(u8, line, separator)) |i| i + separator.len else 0;
                try writeFileProblem(writer, out.file_path, out.severity, line[start..]);
            }
        }
    }
    try writer.writeAll(if (first) "]\n" else "\n]\n");
}

test "writeArray joins objects and escapes text errors, even ones starting with {" {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeArray(&.{
        .{ .file_path = "a.js", .text = "{\"a\":1}\n", .is_json = true },
        .{ .file_path = "b.js", .text = "", .is_json = true },
        .{ .file_path = "{x.js", .text = "{x.js: error: bad \"q\"\n", .is_json = false },
    }, &w);
    try std.testing.expectEqualStrings(
        "[\n  {\"a\":1},\n  {\"file\":\"{x.js\",\"line\":null,\"column\":null,\"severity\":\"error\",\"rule\":null,\"message\":\"bad \\\"q\\\"\"}\n]\n",
        w.buffered(),
    );
    // The runner escapes the path in the text.
    w = .fixed(&buf);
    try writeArray(&.{.{ .file_path = "a: error: \nb.js", .text = "a: error: \\nb.js: error: bad\n", .is_json = false }}, &w);
    try std.testing.expectEqualStrings(
        "[\n  {\"file\":\"a: error: \\nb.js\",\"line\":null,\"column\":null,\"severity\":\"error\",\"rule\":null,\"message\":\"bad\"}\n]\n",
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

test "writeString replaces invalid UTF-8 and keeps valid multibyte text" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeString(&w, "a\xffb\xc3\xa9\x01");
    try std.testing.expectEqualStrings("\"a\\ufffdb\xc3\xa9\\u0001\"", w.buffered());
}

test "appendDiagnostic leaves the buffer unchanged on failure" {
    var mem: [16]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&mem);
    var buf: std.ArrayList(u8) = try .initCapacity(fba.allocator(), 8);
    buf.appendSliceAssumeCapacity("keep\n");
    try std.testing.expectError(error.WriteFailed, appendDiagnostic(&buf, fba.allocator(), "a-long-file-name.js", 1, 1, "error", "no-var", null));
    try std.testing.expectEqualStrings("keep\n", buf.items);
}

test "writeFileError prints a one-element array" {
    var b: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    try writeFileError(&w, "x.js", "could not read file");
    try std.testing.expectEqualStrings(
        "[\n  {\"file\":\"x.js\",\"line\":null,\"column\":null,\"severity\":\"error\",\"rule\":null,\"message\":\"could not read file\"}\n]\n",
        w.buffered(),
    );
}
