//! Byte offset to line and column, with columns counted in UTF-16 code units
//! as ESLint counts them. Offsets stay bytes everywhere else.

const std = @import("std");
const computeLineStarts = @import("es_parser").span.computeLineStarts;

pub const ColumnIndex = struct {
    allocator: std.mem.Allocator,
    source: []const u8,
    /// Byte offset of each line start. Empty until the first lookup when the
    /// caller had none to pass.
    line_starts: []const u32,
    owned_line_starts: []u32 = &.{},
    /// `marks[k]` is the first character boundary at or after byte `k * stride`.
    /// Built on the first lookup more than `stride` bytes into a line, so that
    /// later lookups do not walk the line again.
    marks: []Mark = &.{},

    const stride = 256;
    const Mark = struct { byte: u32, units: u32 };

    /// Both `line` and `column` are zero-based.
    pub const Position = struct { line: u32, column: u32 };

    pub fn init(allocator: std.mem.Allocator, source: []const u8, line_starts: []const u32) ColumnIndex {
        return .{ .allocator = allocator, .source = source, .line_starts = line_starts };
    }

    pub fn deinit(self: *ColumnIndex) void {
        self.allocator.free(self.owned_line_starts);
        self.allocator.free(self.marks);
    }

    pub fn locate(self: *ColumnIndex, offset: u32) Position {
        if (self.line_starts.len == 0) {
            self.owned_line_starts = computeLineStarts(self.allocator, self.source) catch &.{};
            self.line_starts = self.owned_line_starts;
        }
        const end: u32 = @min(offset, @as(u32, @intCast(self.source.len)));
        var lo: usize = 0;
        var hi: usize = self.line_starts.len;
        while (lo + 1 < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.line_starts[mid] <= end) lo = mid else hi = mid;
        }
        const line_start: u32 = if (self.line_starts.len == 0) 0 else self.line_starts[lo];
        var column = self.unitsBetween(line_start, end);
        // ESLint drops a byte order mark before it counts.
        if (lo == 0 and std.mem.startsWith(u8, self.source, "\xEF\xBB\xBF")) column -|= 1;
        return .{ .line = @intCast(lo), .column = column };
    }

    fn unitsBetween(self: *ColumnIndex, start: u32, end: u32) u32 {
        if (end - start > stride) {
            if (self.marks.len == 0) self.buildMarks();
            if (self.marks.len != 0) return self.unitsBefore(end) - self.unitsBefore(start);
        }
        return count(self.source, start, end);
    }

    fn unitsBefore(self: *const ColumnIndex, offset: u32) u32 {
        var k = offset / stride;
        if (self.marks[k].byte > offset) k -= 1;
        const mark = self.marks[k];
        return mark.units + count(self.source, mark.byte, offset);
    }

    fn buildMarks(self: *ColumnIndex) void {
        const marks = self.allocator.alloc(Mark, self.source.len / stride + 1) catch return;
        var byte: u32 = 0;
        var units: u32 = 0;
        for (marks, 0..) |*mark, k| {
            const target = k * stride;
            while (byte < target and byte < self.source.len) {
                const char = step(self.source, byte, self.source.len);
                byte += char.bytes;
                units += char.units;
            }
            mark.* = .{ .byte = byte, .units = units };
        }
        self.marks = marks;
    }

    fn count(source: []const u8, start: u32, end: u32) u32 {
        var i = start;
        var units: u32 = 0;
        while (i < end) {
            const char = step(source, i, end);
            i += char.bytes;
            units += char.units;
        }
        return units;
    }

    /// The character at `i`, cut off at `end`. A byte that does not start a
    /// well-formed sequence counts as one unit, like the U+FFFD it decodes to.
    /// An offset between the two surrogates of a pair counts one unit of it.
    fn step(source: []const u8, i: u32, end: usize) struct { bytes: u32, units: u32 } {
        const lead = source[i];
        const want: u32 = switch (lead) {
            0xC0...0xDF => 2,
            0xE0...0xEF => 3,
            0xF0...0xF7 => 4,
            else => 1,
        };
        var bytes: u32 = 1;
        while (bytes < want and i + bytes < end and source[i + bytes] & 0xC0 == 0x80) bytes += 1;
        const units: u32 = if (want < 4) 1 else if (bytes == 4) 2 else @intFromBool(bytes >= 2);
        return .{ .bytes = bytes, .units = units };
    }
};

test "columns count UTF-16 code units" {
    const testing = std.testing;
    // BOM, then a two-byte, a three-byte and a four-byte character, a tab, CRLF
    // and U+2028.
    const source = "\xEF\xBB\xBFé€😀\tx\r\n€x\u{2028}😀x";
    var index = ColumnIndex.init(testing.allocator, source, &.{});
    defer index.deinit();
    const cases = [_]struct { after: []const u8, line: u32, column: u32 }{
        .{ .after = "\xEF\xBB\xBF", .line = 0, .column = 0 },
        .{ .after = "\xEF\xBB\xBFé€😀\t", .line = 0, .column = 5 },
        .{ .after = "\xEF\xBB\xBFé€😀\tx\r\n€", .line = 1, .column = 1 },
        .{ .after = "\xEF\xBB\xBFé€😀\tx\r\n€x\u{2028}😀", .line = 2, .column = 2 },
    };
    for (cases) |case| {
        const got = index.locate(@intCast(case.after.len));
        try testing.expectEqual(case.line, got.line);
        try testing.expectEqual(case.column, got.column);
    }
}

test "columns on a long line match a walk from the line start" {
    const testing = std.testing;
    const unit = "é€😀x\xFF";
    var buffer: [2 + unit.len * 200]u8 = undefined;
    @memcpy(buffer[0..2], "a\n");
    for (0..200) |i| @memcpy(buffer[2 + i * unit.len ..][0..unit.len], unit);
    const source: []const u8 = &buffer;
    var index = ColumnIndex.init(testing.allocator, source, &.{});
    defer index.deinit();
    var offset: u32 = 2;
    while (offset <= source.len) : (offset += 1) {
        try testing.expectEqual(ColumnIndex.count(source, 2, offset), index.locate(offset).column);
    }
}
