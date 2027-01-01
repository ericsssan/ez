const std = @import("std");
const escaped = @import("lint_output.zig").escaped;
const es_parser = @import("es_parser");
const stat_size = @import("stat_size.zig");
const Io = std.Io;
const GitIgnore = @import("../linter/gitignore.zig").GitIgnore;
const Language = @import("es_parser").token.Language;
const Config = @import("../linter/config.zig").Config;

/// Directories that are always skipped during recursive discovery,
/// regardless of .gitignore settings.
const always_skip_dirs = [_][]const u8{
    "node_modules",
    ".git",
};

/// Discovers JavaScript source files from a mixture of explicit file paths
/// and directory arguments.  Directories are walked recursively; files are
/// filtered by extension.  Hidden directories (those starting with `.`)
/// and well-known non-source directories (`node_modules`, `.git`) are
/// automatically skipped.
pub const FileDiscovery = struct {
    allocator: std.mem.Allocator,
    files: std.ArrayList([]const u8),
    /// Parallel array — sizes[i] is the on-disk size of files[i] when
    /// `collect_sizes` is true.  When false, this remains empty.
    sizes: std.ArrayList(u64),
    /// Whether to stat each file during discovery to record size.  Adds
    /// ~1µs/file on macOS (1500-file corpus → ~1.5ms).  Useful for the
    /// hybrid scheduler to skip sampling later.  Off by default.
    collect_sizes: bool = false,
    gitignore: ?*const GitIgnore,

    pub fn init(allocator: std.mem.Allocator) FileDiscovery {
        return .{
            .allocator = allocator,
            .files = .empty,
            .sizes = .empty,
            .gitignore = null,
        };
    }

    pub fn deinit(self: *FileDiscovery) void {
        for (self.files.items) |path| {
            self.allocator.free(path);
        }
        self.files.deinit(self.allocator);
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

    /// Attach an optional GitIgnore instance.  When set, discovered paths
    /// are checked against the ignore patterns and skipped if matched.
    pub fn setGitIgnore(self: *FileDiscovery, gi: *const GitIgnore) void {
        self.gitignore = gi;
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

    /// Recursively discover JavaScript files in the given directory.
    ///
    /// Uses `Io.Dir.walk` for recursive traversal.  Hidden directories,
    /// `node_modules`, and `.git` are pruned automatically.  If a GitIgnore
    /// instance is attached, matching paths are also skipped.
    pub fn addDirectory(self: *FileDiscovery, io: Io, base_path: []const u8) !void {
        const cwd = Io.Dir.cwd();
        const dir = cwd.openDir(io, base_path, .{ .iterate = true }) catch |err| {
            std.debug.print("ez: cannot open directory '{f}': {}\n", .{ escaped(base_path), err });
            return;
        };

        var walker = dir.walk(self.allocator) catch |err| {
            std.debug.print("ez: cannot walk directory '{f}': {}\n", .{ escaped(base_path), err });
            return;
        };
        defer walker.deinit();

        while (true) {
            const maybe_entry = walker.next(io) catch break;
            const entry = maybe_entry orelse break;

            switch (entry.kind) {
                .file => {
                    const name = entry.basename;
                    if (!hasJsExtension(name)) continue;

                    // Build the full relative path: base_path + "/" + walker sub-path.
                    const rel_path = entry.path;
                    const full_path = if (base_path.len > 0 and !std.mem.eql(u8, base_path, "."))
                        try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ base_path, rel_path })
                    else
                        try self.allocator.dupe(u8, rel_path);
                    errdefer self.allocator.free(full_path);

                    // Check gitignore.
                    if (self.gitignore) |gi| {
                        if (gi.isIgnored(full_path, false)) {
                            self.allocator.free(full_path);
                            continue;
                        }
                    }

                    try self.files.append(self.allocator, full_path);
                    if (self.collect_sizes) {
                        try self.sizes.append(self.allocator, statFileSize(full_path));
                    }
                },
                else => {},
            }
        }
    }

    /// Process a single CLI argument — auto-detect whether it is a file or
    /// directory and handle accordingly.
    pub fn addPath(self: *FileDiscovery, io: Io, path: []const u8) !void {
        // If the path has a JS extension, treat it as an explicit file
        // regardless of whether it is actually a directory name.
        if (hasJsExtension(path)) {
            try self.addFile(path);
            return;
        }

        // Otherwise, attempt to open as a directory.  If that succeeds it is
        // a directory; if it fails fall through and try as a file.
        const cwd = Io.Dir.cwd();
        if (cwd.openDir(io, path, .{})) |_| {
            try self.addDirectory(io, path);
            return;
        } else |_| {}

        // Not a recognized file and not a directory — skip.
        std.debug.print("ez: skipping '{f}' (not a recognized source file or directory)\n", .{escaped(path)});
    }

    /// Return the collected file paths as a slice.
    pub fn getFiles(self: *const FileDiscovery) []const []const u8 {
        return self.files.items;
    }

    /// Filter discovered files against config include/exclude patterns.
    pub fn filterByConfig(self: *FileDiscovery, io: Io, config: *const Config) !void {
        if (!config.hasPatterns()) return;

        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd = cwd_buf[0..try std.process.currentPath(io, &cwd_buf)];
        const base = config.pattern_base orelse ".";
        var relative: std.ArrayList(u8) = .empty;
        defer relative.deinit(self.allocator);

        var i: usize = 0;
        while (i < self.files.items.len) {
            const path = self.files.items[i];
            // Use the rebased path only for matching. Keep the original for IO and diagnostics.
            relative.clearRetainingCapacity();
            try std.fs.path.relativeAppendPosix(self.allocator, &relative, cwd, base, path);
            if (!config.shouldLintFile(relative.items)) {
                self.allocator.free(path);
                _ = self.files.swapRemove(i);
            } else {
                i += 1;
            }
        }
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

/// Returns `true` if the directory name should always be skipped.
fn shouldSkipDir(name: []const u8) bool {
    // Hidden directories (starting with '.').
    if (name.len > 0 and name[0] == '.') return true;

    inline for (always_skip_dirs) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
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

test "shouldSkipDir" {
    const expect = std.testing.expect;
    try expect(shouldSkipDir("node_modules"));
    try expect(shouldSkipDir(".git"));
    try expect(shouldSkipDir(".hidden"));
    try expect(!shouldSkipDir("src"));
    try expect(!shouldSkipDir("lib"));
}
