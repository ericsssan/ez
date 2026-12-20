//! One disposable result per caller-selected cache directory.
const std = @import("std");
const Io = std.Io;
const InputFile = @import("../project_graph.zig").InputFile;
const Blake3 = std.crypto.hash.Blake3;
const Digest = [Blake3.digest_length]u8;

const filename = "ez-unused-exports.cache";
const format = "EZ unused exports v1\n";
const header_len = format.len + 2 * Blake3.digest_length;
pub const max_output = 1024 * 1024;

pub fn key(inputs: []InputFile) Digest {
    std.mem.sort(InputFile, inputs, {}, struct {
        fn lessThan(_: void, a: InputFile, b: InputFile) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);

    var hash = Blake3.init(.{});
    hash.update(&@import("project_options").implementation);
    hashField(&hash, @import("builtin").zig_version_string);
    // The normalized listed files are the resolver's entire search space.
    // The internal/entry role is the only project rule option.
    for (inputs) |input| {
        hashField(&hash, input.path);
        hash.update(&.{@intFromBool(input.entry)});
        hashField(&hash, input.source);
    }
    var digest: Digest = undefined;
    hash.final(&digest);
    return digest;
}

fn hashField(hash: *Blake3, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .little);
    hash.update(&length);
    hash.update(bytes);
}

pub fn load(allocator: std.mem.Allocator, io: Io, dir: Io.Dir, fingerprint: Digest) ?[]const u8 {
    const stat = dir.statFile(io, filename, .{ .follow_symlinks = false }) catch return null;
    if (stat.kind != .file or stat.size < header_len or stat.size > header_len + max_output) return null;
    const record = dir.readFileAlloc(io, filename, allocator, .limited(header_len + max_output + 1)) catch return null;
    if (record.len < header_len or !std.mem.startsWith(u8, record, format)) return null;
    if (!std.mem.eql(u8, record[format.len..][0..Blake3.digest_length], &fingerprint)) return null;
    const output = record[header_len..];
    var digest: Digest = undefined;
    Blake3.hash(output, &digest, .{});
    if (!std.mem.eql(u8, record[header_len - Blake3.digest_length .. header_len], &digest)) return null;
    return output;
}

pub fn save(io: Io, dir: Io.Dir, fingerprint: Digest, output: []const u8) !void {
    var digest: Digest = undefined;
    Blake3.hash(output, &digest, .{});
    var file = try dir.createFileAtomic(io, filename, .{ .replace = true });
    defer file.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.file.writer(io, &buffer);
    try writer.interface.writeAll(format);
    try writer.interface.writeAll(&fingerprint);
    try writer.interface.writeAll(&digest);
    try writer.interface.writeAll(output);
    try writer.interface.flush();
    try file.replace(io);
}
