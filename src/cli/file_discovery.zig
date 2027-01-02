const std = @import("std");
const escaped = @import("lint_output.zig").escaped;
const es_parser = @import("es_parser");
const stat_size = @import("stat_size.zig");
const Io = std.Io;
const Language = @import("es_parser").token.Language;
const Config = @import("../linter/config.zig").Config;
const nearestConfigDirectory = @import("../linter/config_resolver.zig").nearestConfigDirectory;

/// The one place that decides which files are linted. Directory arguments are
/// searched recursively for source files, without following symbolic links. As
/// in ESLint, `node_modules` and `.git` are skipped, other hidden directories
/// are not, and the config can leave out more.
pub const FileDiscovery = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList([]const u8),
    /// Arguments and directories to report on that are not in `files`.
    problems: std.ArrayList(Problem) = .empty,
    config: ?*const Config = null,
    /// Whether `node_modules` and `.git` count from the directory of the config
    /// nearest to an argument, as in ESLint, and not from the working directory.
    use_nearest_config: bool = false,
    cwd_buf: [std.fs.max_path_bytes]u8 = undefined,
    cwd: []const u8 = "",
    relative: std.ArrayList(u8) = .empty,
    /// Parallel array — sizes[i] is the on-disk size of files[i] when
    /// `collect_sizes` is true.  When false, this remains empty.
    sizes: std.ArrayList(u64),
    /// Whether to stat each file during discovery to record size.  Adds
    /// ~1µs/file on macOS (1500-file corpus → ~1.5ms).  Useful for the
    /// hybrid scheduler to skip sampling later.  Off by default.
    collect_sizes: bool = false,

    pub const Problem = struct {
        path: []const u8,
        message: []const u8,
        /// Why `path` could not be read, or null if it was ignored.
        err: ?anyerror,
    };

    pub fn init(allocator: std.mem.Allocator) FileDiscovery {
        return .{
            .allocator = allocator,
            .files = .empty,
            .sizes = .empty,
        };
    }

    pub fn deinit(self: *FileDiscovery) void {
        for (self.files.items) |path| {
            self.allocator.free(path);
        }
        self.files.deinit(self.allocator);
        for (self.problems.items) |problem| self.allocator.free(problem.path);
        self.problems.deinit(self.allocator);
        self.relative.deinit(self.allocator);
        self.sizes.deinit(self.allocator);
    }

    pub fn setCollectSizes(self: *FileDiscovery, on: bool) void {
        self.collect_sizes = on;
    }

    /// Returns the size of `files[i]` if `collect_sizes` was on during
    /// discovery, or 0 if sizes weren't collected.
    pub fn getSize(self: *const FileDiscovery, i: usize) u64 {
        if (i >= self.sizes.items.len) return 0;
        return self.sizes.items[i];
    }

    /// Add a single file path directly (caller already verified the extension).
    pub fn addFile(self: *FileDiscovery, path: []const u8) !void {
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.files.append(self.allocator, owned);
        if (self.collect_sizes) {
            try self.sizes.append(self.allocator, statFileSize(owned));
        }
    }

    /// Report `path` instead of linting it.
    pub fn addProblem(self: *FileDiscovery, path: []const u8, message: []const u8, err: ?anyerror) !void {
        if (err) |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        try self.problems.append(self.allocator, .{ .path = owned, .message = message, .err = err });
    }

    /// An unreadable directory is a problem, unless the config surely leaves out
    /// everything in it.
    fn addUnreadableDirectory(self: *FileDiscovery, io: Io, path: []const u8, err: anyerror) !void {
        if (self.config) |config| {
            if (config.excludesAllBelow(try self.relativePath(io, config.pattern_base orelse ".", path))) return;
        }
        try self.addProblem(path, "could not read directory", err);
    }

    /// Add the source files below `base_path`. What cannot be read becomes a
    /// problem, and the search goes on.
    pub fn addDirectory(self: *FileDiscovery, io: Io, base_path: []const u8) !void {
        const Level = struct { iter: Io.Dir.Iterator, path_len: usize };
        var levels: std.ArrayList(Level) = .empty;
        defer {
            for (levels.items) |level| level.iter.reader.dir.close(io);
            levels.deinit(self.allocator);
        }
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(self.allocator);
        if (!std.mem.eql(u8, base_path, ".")) try path.appendSlice(self.allocator, base_path);
        // The separator is added below, except after the root directory.
        while (path.items.len > 1 and path.getLast() == '/') path.items.len -= 1;

        const root = Io.Dir.cwd().openDir(io, base_path, .{ .iterate = true }) catch |err|
            return self.addUnreadableDirectory(io, base_path, err);
        levels.append(self.allocator, .{ .iter = root.iterate(), .path_len = path.items.len }) catch |err| {
            root.close(io);
            return err;
        };

        while (levels.items.len > 0) {
            const level = &levels.items[levels.items.len - 1];
            const dir = level.iter.reader.dir;
            path.shrinkRetainingCapacity(level.path_len);
            const next = level.iter.next(io) catch |err| failed: {
                try self.addUnreadableDirectory(io, if (path.items.len == 0) "." else path.items, err);
                break :failed null;
            };
            const entry = next orelse {
                dir.close(io);
                _ = levels.pop();
                continue;
            };
            if (path.items.len > 0 and path.getLast() != '/') try path.append(self.allocator, '/');
            try path.appendSlice(self.allocator, entry.name);

            const is_source = hasJsExtension(entry.name);
            // Some file systems do not give the kind of an entry. If it cannot be
            // found out, opening the entry as the likely kind reports the error.
            const kind = if (entry.kind != .unknown) entry.kind else if (dir.statFile(io, entry.name, .{ .follow_symlinks = false })) |stat|
                stat.kind
            else |_| if (is_source) Io.File.Kind.file else .directory;
            if (kind == .directory and !isSkippedDirectory(entry.name)) {
                const child = dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| {
                    try self.addUnreadableDirectory(io, path.items, err);
                    continue;
                };
                levels.append(self.allocator, .{ .iter = child.iterate(), .path_len = path.items.len }) catch |err| {
                    child.close(io);
                    return err;
                };
            } else if (kind == .file and is_source) {
                if (try self.configIgnoreReason(io, path.items) == null) try self.addFile(path.items);
            }
        }
    }

    /// Add one argument: a directory, or a file named by the user, who is told
    /// when it is ignored. As in ESLint, naming an ignored directory is an error.
    pub fn addPath(self: *FileDiscovery, io: Io, path: []const u8) !void {
        const is_directory = (try Io.Dir.cwd().statFile(io, path, .{})).kind == .directory;
        if (!is_directory and !hasJsExtension(path)) {
            std.debug.print("ez: skipping '{f}' (not a recognized source file or directory)\n", .{escaped(path)});
            return;
        }
        var skipped = skippedPart(try self.relativePath(io, "/", path));
        if (skipped != null) {
            var base: []const u8 = ".";
            const absolute = try std.fs.path.resolvePosix(self.allocator, &.{ self.cwd, path });
            defer self.allocator.free(absolute);
            if (self.use_nearest_config) {
                const start = if (is_directory) absolute else std.fs.path.dirnamePosix(absolute).?;
                base = try nearestConfigDirectory(self.allocator, io, start) orelse ".";
            }
            skipped = skippedPart(try self.relativePath(io, base, path));
        }

        if (is_directory) {
            if (skipped != null) return error.DirectoryIgnored;
            return self.addDirectory(io, path);
        }
        const reason = if (skipped) |name|
            if (std.mem.eql(u8, name, "node_modules"))
                "File ignored by default because it is located under the node_modules directory."
            else
                ignored_by_pattern
        else
            try self.configIgnoreReason(io, path);
        if (reason) |message| try self.addProblem(path, message, null) else try self.addFile(path);
    }

    /// Return the collected file paths as a slice.
    pub fn getFiles(self: *const FileDiscovery) []const []const u8 {
        return self.files.items;
    }

    const ignored_by_pattern = "File ignored because of a matching ignore pattern.";

    /// ESLint's reason for not linting `path` under the config, or null.
    fn configIgnoreReason(self: *FileDiscovery, io: Io, path: []const u8) !?[]const u8 {
        const config = self.config orelse return null;
        if (!config.hasPatterns()) return null;
        const relative = try self.relativePath(io, config.pattern_base orelse ".", path);
        if (config.shouldLintFile(relative)) return null;
        return if (config.excludes(relative)) ignored_by_pattern else "File ignored because no matching configuration was supplied.";
    }

    /// `path` as seen from `base`. Keep the original for IO and diagnostics.
    /// Valid until the next call.
    fn relativePath(self: *FileDiscovery, io: Io, base: []const u8, path: []const u8) ![]const u8 {
        if (self.cwd.len == 0) self.cwd = self.cwd_buf[0..try std.process.currentPath(io, &self.cwd_buf)];
        self.relative.clearRetainingCapacity();
        try std.fs.path.relativeAppendPosix(self.allocator, &self.relative, self.cwd, base, path);
        return self.relative.items;
    }

    /// Sort the collected files lexicographically for deterministic output.
    pub fn sortFiles(self: *FileDiscovery) void {
        const items = self.files.items;
        std.sort.pdq([]const u8, items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);
    }
};

// ── Helpers ────────────────────────────────────────────────────────

/// Stat a file and return its size in bytes, or 0 on error. Uses macOS's
/// stat() syscall directly — faster than Zig's std.fs.Dir.statFile path.
fn statFileSize(path: []const u8) u64 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= path_buf.len) return 0;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(&path_buf);
    return stat_size.pathSize(path_z) orelse 0;
}

/// Returns `true` if `name` ends with a recognized source file extension.
pub fn hasJsExtension(name: []const u8) bool {
    return Language.fromExtension(name) != null;
}

/// Native CLI source type. Explicit config wins; otherwise, as in ESLint, `.cjs`
/// is CommonJS and every other extension is a module.
pub fn parseOptionsForFile(path: []const u8, language_options: ?*const std.json.Value, experimental_decorators: bool) @import("es_parser").Parser.ParseOptions {
    const parser_options = jsonField(language_options, "parserOptions");
    const source_type = sourceType(language_options);
    const is_commonjs = isCommonJs(path, language_options);
    const is_module = if (source_type) |st| st == .module else !is_commonjs;
    const global_return = jsonField(jsonField(parser_options, "ecmaFeatures"), "globalReturn");
    return .{
        .language = Language.fromExtension(path) orelse .js,
        .is_module = is_module,
        .global_return = !is_module and (is_commonjs or (if (global_return) |flag| flag.* == .bool and flag.bool else false)),
        .experimental_decorators = experimental_decorators,
        .emit_events = true,
    };
}

/// Whether the native CLI parses `path` as CommonJS.
pub fn isCommonJs(path: []const u8, language_options: ?*const std.json.Value) bool {
    return if (sourceType(language_options)) |st| st == .commonjs else std.mem.endsWith(u8, path, ".cjs");
}

/// Parses like `Parser.parseWithOptions`, but accepts what typescript-eslint
/// does in TypeScript files: `import` and `export` whatever the source type, and
/// in modules `with` and some other code only strict mode forbids (the module is
/// still scoped as strict). A script stays scoped as a script, but es-parser may
/// parse what follows an `import` or `export` in it as module code.
pub fn parseSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    tokens: es_parser.ast.Ast.TokenList.Slice,
    options: es_parser.Parser.ParseOptions,
) !es_parser.ast.Ast {
    var tree = try es_parser.Parser.parseWithOptions(allocator, source, tokens, options);
    errdefer tree.deinit(allocator);
    const is_typescript = options.language.isTs();
    if (is_typescript and options.is_module and tree.errors.len > 0 and !hasStrictLiteralError(tree.errors)) {
        // Angle splitting leaves the lexer tokens intact. TSX can still rewrite
        // JSX text in place when the AST borrows those tokens.
        if (options.language == .tsx and !tree.owns_tokens) {
            var lexed = try es_parser.Lexer.tokenizeWithOptions(allocator, source, options.language, options.is_module);
            defer lexed.deinit(allocator);
            var restored = tokens;
            for (0..restored.len) |i| restored.set(i, lexed.tokens.get(i));
        }
        var sloppy = options;
        sloppy.is_strict = false;
        const reparsed = try es_parser.Parser.parseWithOptions(allocator, source, tokens, sloppy);
        tree.deinit(allocator);
        tree = reparsed;
    }
    if (is_typescript and !options.is_module and tree.errors.len > 0) {
        var kept: std.ArrayList(es_parser.diagnostic.Diagnostic) = .empty;
        errdefer kept.deinit(allocator);
        try kept.ensureTotalCapacityPrecise(allocator, tree.errors.len);
        for (tree.errors) |err| {
            if (!isModuleModeError(err.message)) kept.appendAssumeCapacity(err);
        }
        if (kept.items.len < tree.errors.len) {
            const errors = try kept.toOwnedSlice(allocator);
            for (tree.errors) |err| {
                if (isModuleModeError(err.message)) allocator.free(err.message);
            }
            allocator.free(tree.errors);
            tree.errors = errors;
        } else kept.deinit(allocator);
    }
    return tree;
}

/// Strict mode's errors for literals, which stay reported in TypeScript modules.
fn hasStrictLiteralError(errors: []const es_parser.diagnostic.Diagnostic) bool {
    for (errors) |err| {
        for ([_][]const u8{ "Octal escape sequences", "\\8 and \\9", "Octal literals", "Decimals with leading zeros" }) |prefix| {
            if (std.mem.startsWith(u8, err.message, prefix)) return true;
        }
    }
    return false;
}

fn isModuleModeError(message: []const u8) bool {
    return std.mem.eql(u8, message, "import declarations require module mode") or
        std.mem.eql(u8, message, "export declarations require module mode");
}

fn jsonField(value: ?*const std.json.Value, key: []const u8) ?*const std.json.Value {
    const object = value orelse return null;
    return if (object.* == .object) object.object.getPtr(key) else null;
}

const SourceType = enum { script, module, commonjs };

fn sourceType(value: ?*const std.json.Value) ?SourceType {
    const field = jsonField(value, "sourceType") orelse return null;
    return if (field.* == .string) std.meta.stringToEnum(SourceType, field.string) else null;
}

fn skippedPart(path: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, path, '/');
    return while (parts.next()) |part| {
        if (isSkippedDirectory(part)) break part;
    } else null;
}

/// Directories that ESLint ignores by default, too.
fn isSkippedDirectory(name: []const u8) bool {
    return std.mem.eql(u8, name, "node_modules") or std.mem.eql(u8, name, ".git");
}

// ── Tests ──────────────────────────────────────────────────────────

test "hasJsExtension" {
    const expect = std.testing.expect;
    try expect(hasJsExtension("index.js"));
    try expect(hasJsExtension("utils.mjs"));
    try expect(hasJsExtension("config.cjs"));
    try expect(!hasJsExtension("style.css"));
    try expect(!hasJsExtension("readme.md"));
    try expect(!hasJsExtension("data.json"));
}

test "isSkippedDirectory" {
    const expect = std.testing.expect;
    try expect(isSkippedDirectory("node_modules"));
    try expect(isSkippedDirectory(".git"));
    try expect(!isSkippedDirectory(".github"));
    try expect(!isSkippedDirectory(".hidden"));
    try expect(!isSkippedDirectory("src"));
}

fn findInTree(allocator: std.mem.Allocator, root: []const u8) !void {
    const io = std.testing.io;
    var discovery = FileDiscovery.init(allocator);
    defer discovery.deinit();
    try discovery.addPath(io, root);
    try discovery.addProblem("missing", "could not read file", error.FileNotFound);
    try std.testing.expectEqual(2, discovery.files.items.len);
    try std.testing.expectEqual(1, discovery.problems.items.len);
}

test "out of memory ends the search" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b");
    try tmp.dir.createDirPath(io, "node_modules");
    for ([_][]const u8{ "a/b/x.js", "a/y.ts", "a/z.txt", "node_modules/m.js" }) |path|
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    const root = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer std.testing.allocator.free(root);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, findInTree, .{root});
    var discovery = FileDiscovery.init(std.testing.allocator);
    try std.testing.expectError(error.OutOfMemory, discovery.addProblem("a", "could not read directory", error.OutOfMemory));
}
