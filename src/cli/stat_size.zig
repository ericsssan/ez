//! File-size lookups for the CLI's raw-syscall read paths.
//!
//! `std.c.fstat` and `std.c.fstatat` are `void` on Linux in Zig 0.17 (glibc
//! only exports the versioned `stat64` family), so Linux goes through
//! `statx`. Every other target keeps the plain libc calls.

const std = @import("std");
const builtin = @import("builtin");

const is_linux = builtin.os.tag == .linux;

/// Size in bytes of the open file `fd`, or null if it can't be stat'ed.
pub fn fdSize(fd: std.posix.fd_t) ?u64 {
    if (is_linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .SIZE = true }, &stx) != 0) return null;
        return stx.size;
    }
    var st: std.posix.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0) return null;
    return if (st.size < 0) null else @intCast(st.size);
}

/// Size in bytes of the file at `path` (relative to the cwd), or null if it
/// can't be stat'ed. One syscall, no open/close.
pub fn pathSize(path: [*:0]const u8) ?u64 {
    if (is_linux) {
        var stx: std.os.linux.Statx = undefined;
        if (std.c.statx(std.posix.AT.FDCWD, path, 0, .{ .SIZE = true }, &stx) != 0) return null;
        return stx.size;
    }
    var st: std.posix.Stat = undefined;
    if (std.c.fstatat(std.posix.AT.FDCWD, path, &st, 0) != 0) return null;
    return if (st.size < 0) null else @intCast(st.size);
}
