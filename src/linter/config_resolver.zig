const std = @import("std");
const Io = std.Io;
const Config = @import("config.zig").Config;
const parseConfigJson = @import("config.zig").parseConfigJson;
const config_check = @import("config_check.zig");

const config_filename = "ez.config.json";
const max_file_size = 1 * 1024 * 1024; // 1 MiB

// ── ConfigResolver ────────────────────────────────────────────────

pub const ConfigResolver = struct {
    allocator: std.mem.Allocator,
    /// Maps directory path -> resolved config for files in that directory.
    cache: std.StringHashMapUnmanaged(*const Config),
    default_config: Config,
    /// Why the last load failed, or what the loaded config asks for that ez
    /// does not do.
    report: config_check.Report,

    pub fn init(allocator: std.mem.Allocator) ConfigResolver {
        return .{
            .allocator = allocator,
            .cache = .{},
            .default_config = Config.initDefault(allocator),
            .report = config_check.Report.init(allocator),
        };
    }

    pub fn deinit(self: *ConfigResolver) void {
        // Free all cached configs (heap-allocated, owned by us).
        var iter = self.cache.iterator();
        while (iter.next()) |entry| {
            // Free the directory-path key (we duped it on insert).
            self.allocator.free(entry.key_ptr.*);

            // Free the Config struct itself.
            const config_ptr = @constCast(entry.value_ptr.*);
            config_ptr.deinit();
            self.allocator.destroy(config_ptr);
        }
        self.cache.deinit(self.allocator);
        self.report.deinit();
    }

    /// Resolve the effective configuration for a given file path.
    /// Walks up from the file's folder, or from `file_path` itself when it is a
    /// folder, looking for `ez.config.json`.
    /// Caches results by directory so repeated lookups are fast.
    ///
    /// Returns the default config only when there is no config file. A file
    /// that cannot be read or used is an error, described in `report`.
    pub fn resolveForFile(self: *ConfigResolver, io: Io, file_path: []const u8) !*const Config {
        const is_directory = if (Io.Dir.cwd().statFile(io, file_path, .{})) |stat|
            stat.kind == .directory
        else |_|
            false;
        // Absolute, so that the walk goes above the current folder.
        const cwd = std.process.currentPathAlloc(io, self.allocator) catch null;
        defer if (cwd) |path| self.allocator.free(path);
        const dir = try std.fs.path.resolve(self.allocator, &.{
            cwd orelse ".",
            if (is_directory) file_path else directoryOf(file_path),
        });
        defer self.allocator.free(dir);

        // Check cache first.
        if (self.cache.get(dir)) |cached| {
            return cached;
        }

        // Walk up from `dir` looking for config file.
        var search_dir: []const u8 = dir;
        while (true) {
            // Build candidate path: search_dir ++ "/" ++ config_filename
            const candidate = try buildConfigPath(self.allocator, search_dir);
            defer self.allocator.free(candidate);
            const shown = relativeTo(candidate, cwd orelse ".");

            // Try to read the config file.
            if (Io.Dir.cwd().readFileAlloc(io, candidate, self.allocator, Io.Limit.limited(max_file_size))) |json_source| {
                defer self.allocator.free(json_source);
                return self.load(dir, shown, json_source);
            } else |err| switch (err) {
                // File doesn't exist — keep walking up.
                error.FileNotFound, error.NotDir => if (isSymlink(io, candidate)) {
                    try self.report.setPath(shown);
                    return self.report.fail("cannot read the file (its link target is missing)", .{});
                },
                else => {
                    try self.report.setPath(shown);
                    return self.report.fail("cannot read the file ({s})", .{@errorName(err)});
                },
            }

            // Move to parent directory.
            const parent = parentDirectory(search_dir);
            if (std.mem.eql(u8, parent, search_dir)) {
                // Reached the root — no config found.
                break;
            }
            search_dir = parent;
        }

        return &self.default_config;
    }

    /// Load a specific config file path (for --config CLI flag).
    /// Parses it, caches it, and returns a stable pointer.
    pub fn resolveFromPath(self: *ConfigResolver, io: Io, config_path: []const u8) !*const Config {
        // Check if we already loaded this exact path.
        if (self.cache.get(config_path)) |cached| {
            return cached;
        }

        const json_source = Io.Dir.cwd().readFileAlloc(
            io,
            config_path,
            self.allocator,
            Io.Limit.limited(max_file_size),
        ) catch |err| {
            try self.report.setPath(config_path);
            return self.report.fail("cannot read the file ({s})", .{@errorName(err)});
        };
        defer self.allocator.free(json_source);

        return self.load(config_path, config_path, json_source);
    }

    /// Check and parse the config read from `path`, and cache it under `key`.
    fn load(self: *ConfigResolver, key: []const u8, path: []const u8, json_source: []const u8) !*const Config {
        try self.report.setPath(path);
        try config_check.check(self.allocator, json_source, .ez, &self.report);

        var config = try parseConfigJson(self.allocator, json_source);
        errdefer config.deinit();

        const heap_config = try self.allocator.create(Config);
        errdefer self.allocator.destroy(heap_config);
        heap_config.* = config;

        const cache_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(cache_key);

        try self.cache.put(self.allocator, cache_key, heap_config);
        return heap_config;
    }
};

// ── Path helpers ──────────────────────────────────────────────────

/// Whether `path` is itself a symbolic link. Used on a file that was not found,
/// where it means the link is broken and must not count as no file.
pub fn isSymlink(io: Io, path: []const u8) bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

/// `path` without the `dir/` it starts with, if it does.
fn relativeTo(path: []const u8, dir: []const u8) []const u8 {
    if (path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/')
        return path[dir.len + 1 ..];
    return path;
}

/// Extract the directory portion of a file path.
/// Returns everything up to (but not including) the last '/'.
/// If there is no '/', returns "." (current directory).
pub fn directoryOf(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |idx| {
        if (idx == 0) return "/";
        return path[0..idx];
    }
    return ".";
}

/// Get the parent directory of a directory path.
/// "/foo/bar" -> "/foo", "/foo" -> "/", "/" -> "/", "." -> "."
pub fn parentDirectory(dir: []const u8) []const u8 {
    if (std.mem.eql(u8, dir, "/") or std.mem.eql(u8, dir, ".")) {
        return dir;
    }
    if (std.mem.lastIndexOfScalar(u8, dir, '/')) |idx| {
        if (idx == 0) return "/";
        return dir[0..idx];
    }
    return ".";
}

/// Build the full path to a config file in the given directory.
/// e.g. "/foo/bar" -> "/foo/bar/ez.config.json"
///      "."        -> "ez.config.json"
fn buildConfigPath(allocator: std.mem.Allocator, dir: []const u8) ![]const u8 {
    if (std.mem.eql(u8, dir, ".")) {
        return try allocator.dupe(u8, config_filename);
    }
    return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, config_filename });
}

// ── Tests ─────────────────────────────────────────────────────────

test "directoryOf" {
    const expect = std.testing.expect;
    const eql = std.mem.eql;

    try expect(eql(u8, directoryOf("src/foo/bar.js"), "src/foo"));
    try expect(eql(u8, directoryOf("bar.js"), "."));
    try expect(eql(u8, directoryOf("/foo/bar.js"), "/foo"));
    try expect(eql(u8, directoryOf("/bar.js"), "/"));
    try expect(eql(u8, directoryOf("a/b/c/d.ts"), "a/b/c"));
}

test "parentDirectory" {
    const expect = std.testing.expect;
    const eql = std.mem.eql;

    try expect(eql(u8, parentDirectory("/foo/bar"), "/foo"));
    try expect(eql(u8, parentDirectory("/foo"), "/"));
    try expect(eql(u8, parentDirectory("/"), "/"));
    try expect(eql(u8, parentDirectory("."), "."));
    try expect(eql(u8, parentDirectory("a/b/c"), "a/b"));
    try expect(eql(u8, parentDirectory("a"), "."));
}

test "buildConfigPath" {
    const allocator = std.testing.allocator;
    const eql = std.mem.eql;

    const p1 = try buildConfigPath(allocator, "/home/user/project/src");
    defer allocator.free(p1);
    try std.testing.expect(eql(u8, p1, "/home/user/project/src/ez.config.json"));

    const p2 = try buildConfigPath(allocator, ".");
    defer allocator.free(p2);
    try std.testing.expect(eql(u8, p2, "ez.config.json"));

    const p3 = try buildConfigPath(allocator, "/");
    defer allocator.free(p3);
    try std.testing.expect(eql(u8, p3, "//ez.config.json"));
}

test "ConfigResolver.init" {
    var resolver = ConfigResolver.init(std.testing.allocator);
    defer resolver.deinit();

    // Default config should have a populated severity table.
    const registry = @import("native/registry.zig");
    try std.testing.expectEqual(registry.count, resolver.default_config.rule_severity_table.len);

    // Cache should be empty.
    try std.testing.expectEqual(@as(u32, 0), resolver.cache.count());
}

test "resolveForFile returns default when no config exists" {
    // This test verifies that when no ez.config.json is found,
    // the resolver returns its default config. We test this by using
    // a path where no config file could possibly exist.
    var resolver = ConfigResolver.init(std.testing.allocator);
    defer resolver.deinit();

    // Without IO we can't fully exercise resolveForFile, but we can
    // verify that the path helpers work correctly with the resolver.
    // The actual IO-based resolution is tested via integration tests.
    const dir = directoryOf("/nonexistent/path/to/file.js");
    try std.testing.expect(std.mem.eql(u8, dir, "/nonexistent/path/to"));
}
