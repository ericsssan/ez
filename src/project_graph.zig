//! Syntax-only dependency graph over an explicit snapshot of project files.
//! Paths are lexical and project-relative, with '/' separators on every host.
//! The builder performs no file discovery, filesystem reads, or type checking.
const std = @import("std");
const parser = @import("es_parser");
const Allocator = std.mem.Allocator;

pub const InputFile = struct {
    path: []const u8,
    source: []const u8,
    /// Configured entry point. Every supplied file participates in the graph.
    entry: bool = false,
};

/// Index into Snapshot.files, local to this snapshot.
pub const FileId = usize;

pub const Dependency = struct {
    kind: enum { import, re_export, dynamic_import, import_equals },
    /// Source byte offset of the declaration or expression.
    offset: u32,
    /// Raw module string contents, excluding quotes, for static ES declarations.
    specifier: ?[]const u8 = null,
    resolution: Resolution = .unsupported,

    pub const Resolution = union(enum) {
        resolved: FileId,
        missing_from_snapshot,
        outside_project,
        unsupported,
    };
};

pub const Incoming = struct {
    from: FileId,
    /// Index into the originating file's dependencies.
    dependency: usize,
};

pub const File = struct {
    input: InputFile,
    /// A file with parser errors can have partial dependency information.
    has_parse_errors: bool = false,
    dependencies: []const Dependency = &.{},
    incoming: []const Incoming = &.{},
};

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// Sorted by normalized path. Dependencies are in source order; incoming
    /// edges are in originating file and source order. Repeated edges are kept.
    files: []const File,

    /// Owns its copy of the inputs. Duplicate normalized paths are rejected.
    /// Static relative references try the exact path, then TS/JS extensions
    /// and directory indexes. Directory specifiers only try indexes.
    /// Package resolution, tsconfig, symlinks, and
    /// extension substitution are outside this lexical lookup. Dynamic imports,
    /// TS import-equals and escaped specifiers are opaque. CommonJS calls are
    /// outside the scope of extraction.
    pub fn build(gpa: Allocator, inputs: []const InputFile) !Snapshot {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const files = try allocator.alloc(File, inputs.len);
        for (inputs, files) |input, *file| {
            if (std.fs.path.isAbsolutePosix(input.path) or
                std.mem.indexOfAny(u8, input.path, "\\:\x00") != null) return error.InvalidProjectPath;
            const path = try std.fs.path.resolveAllocPosix(allocator, &.{input.path});
            if (escapesRoot(path) or std.mem.eql(u8, path, ".")) return error.InvalidProjectPath;
            if (parser.token.Language.fromExtension(path) == null) return error.UnsupportedSourceFile;
            file.* = .{ .input = .{
                .path = path,
                .source = try allocator.dupe(u8, input.source),
                .entry = input.entry,
            } };
        }
        std.mem.sort(File, files, {}, struct {
            fn lessThan(_: void, a: File, b: File) bool {
                return std.mem.lessThan(u8, a.input.path, b.input.path);
            }
        }.lessThan);

        var ids: std.StringHashMapUnmanaged(FileId) = .empty;
        defer ids.deinit(gpa);
        for (files, 0..) |file, id| {
            const entry = try ids.getOrPut(gpa, file.input.path);
            if (entry.found_existing) return error.DuplicateProjectPath;
            entry.value_ptr.* = id;
        }

        const incoming = try gpa.alloc(std.ArrayList(Incoming), files.len);
        defer gpa.free(incoming);
        @memset(incoming, .empty);
        for (files, 0..) |*file, from| {
            try collectDependencies(gpa, allocator, &ids, file);
            for (file.dependencies, 0..) |dependency, index| {
                if (dependency.resolution == .resolved) {
                    try incoming[dependency.resolution.resolved].append(allocator, .{
                        .from = from,
                        .dependency = index,
                    });
                }
            }
        }
        for (files, incoming) |*file, edges| file.incoming = edges.items;
        return .{ .arena = arena, .files = files };
    }

    pub fn deinit(self: *Snapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn collectDependencies(gpa: Allocator, allocator: Allocator, ids: *const std.StringHashMapUnmanaged(FileId), file: *File) !void {
    const source = file.input.source;
    const lang = parser.token.Language.fromExtension(file.input.path).?;
    var lex = try parser.Lexer.tokenizeWithOptions(gpa, source, lang, true);
    defer lex.deinit(gpa);
    var tree = try parser.Parser.parseWithOptions(gpa, source, lex.tokens.slice(), .{
        .language = lang,
        .is_module = true,
    });
    defer tree.deinit(gpa);
    file.has_parse_errors = tree.errors.len != 0;

    var dependencies: std.ArrayList(Dependency) = .empty;
    const root = tree.nodeData(.root);
    const dir = std.fs.path.dirnamePosix(file.input.path) orelse "";
    for (tree.extraSlice(.{ .start = root.lhs.toInt(), .end = root.rhs.toInt() })) |raw| {
        const node = parser.ast.NodeIndex.fromInt(raw);
        const tag = tree.nodeTag(node);
        const data = tree.nodeData(node);
        var dep: Dependency = .{
            .kind = switch (tag) {
                .import_decl => if (data.lhs == .none) .import_equals else .import,
                .export_named_from, .export_all => .re_export,
                else => continue,
            },
            .offset = tree.tokenStart(tree.nodeMainToken(node)),
        };
        if (dep.kind != .import_equals) {
            const literal = if (tag == .export_all) data.lhs else tree.extraData(parser.ast.ImportData, data.lhs.toInt()).source;
            if (literal != .none and tree.nodeTag(literal) == .string_literal) {
                const token = tree.nodeMainToken(literal);
                const raw_text = tree.tokenText(token);
                if (tree.tokenTag(token) == .string_literal and raw_text.len >= 2 and
                    (raw_text[0] == '\'' or raw_text[0] == '"') and raw_text[0] == raw_text[raw_text.len - 1])
                {
                    const body = raw_text[1 .. raw_text.len - 1];
                    dep.specifier = body;
                    dep.resolution = try resolveRelative(gpa, ids, dir, body);
                }
            }
        }
        try dependencies.append(allocator, dep);
    }

    for (tree.nodes.items(.tag), tree.nodes.items(.main_token)) |tag, token| {
        if (tag == .import_expr) {
            try dependencies.append(allocator, .{
                .kind = .dynamic_import,
                .offset = tree.tokenStart(token),
            });
        }
    }
    std.mem.sort(Dependency, dependencies.items, {}, struct {
        fn lessThan(_: void, a: Dependency, b: Dependency) bool {
            return a.offset < b.offset;
        }
    }.lessThan);
    file.dependencies = dependencies.items;
}

fn escapesRoot(path: []const u8) bool {
    return std.mem.eql(u8, path, "..") or std.mem.startsWith(u8, path, "../");
}

fn resolveRelative(gpa: Allocator, ids: *const std.StringHashMapUnmanaged(FileId), dir: []const u8, spec: []const u8) !Dependency.Resolution {
    if (std.mem.indexOfAny(u8, spec, "\\?#:\x00") != null) return .unsupported;
    if (!std.mem.startsWith(u8, spec, "./") and !std.mem.startsWith(u8, spec, "../") and
        !std.mem.eql(u8, spec, ".") and !std.mem.eql(u8, spec, "..")) return .unsupported;

    const directory_only = std.mem.endsWith(u8, spec, "/") or
        std.mem.endsWith(u8, spec, "/.") or std.mem.endsWith(u8, spec, "/..") or
        std.mem.eql(u8, spec, ".") or std.mem.eql(u8, spec, "..");
    const path = try std.fs.path.resolveAllocPosix(gpa, &.{ dir, spec });
    defer gpa.free(path);
    if (escapesRoot(path)) return .outside_project;

    const extensions = [_][]const u8{ ".ts", ".tsx", ".d.ts", ".js", ".jsx", ".mts", ".cts", ".mjs", ".cjs" };
    if (!directory_only) {
        if (ids.get(path)) |id| return .{ .resolved = id };
        for (extensions) |ext| {
            const candidate = try std.mem.concat(gpa, u8, &.{ path, ext });
            defer gpa.free(candidate);
            if (ids.get(candidate)) |id| return .{ .resolved = id };
        }
    }
    const prefix = if (std.mem.eql(u8, path, ".")) "" else path;
    const separator = if (prefix.len == 0) "" else "/";
    for (extensions) |ext| {
        const candidate = try std.mem.concat(gpa, u8, &.{ prefix, separator, "index", ext });
        defer gpa.free(candidate);
        if (ids.get(candidate)) |id| return .{ .resolved = id };
    }
    return .missing_from_snapshot;
}

test "project snapshot resolves imports and barrel re-exports in both directions" {
    const inputs = [_]InputFile{
        .{ .path = "src/main.ts", .entry = true, .source = "import { value } from './barrel'; import './side.js';" },
        .{ .path = "./src/side.js", .source = "export const side = 0;" },
        .{ .path = "src/lib/index.ts", .source = "export * from '../barrel.ts'; export const value = 1;" },
        .{ .path = "src/barrel.ts", .source = "export { value } from './lib'; export * as side from './side.js';" },
    };
    var snapshot = try Snapshot.build(std.testing.allocator, &inputs);
    defer snapshot.deinit();
    const files = snapshot.files;

    try std.testing.expectEqualStrings("src/barrel.ts", files[0].input.path);
    try std.testing.expectEqualStrings("src/lib/index.ts", files[1].input.path);
    try std.testing.expectEqualStrings("src/main.ts", files[2].input.path);
    try std.testing.expectEqualStrings("src/side.js", files[3].input.path);
    try std.testing.expect(files[2].input.entry);
    for (files) |file| try std.testing.expect(!file.has_parse_errors);

    try std.testing.expectEqual(.re_export, files[0].dependencies[0].kind);
    try std.testing.expectEqual(@as(FileId, 1), files[0].dependencies[0].resolution.resolved);
    try std.testing.expectEqual(.re_export, files[0].dependencies[1].kind);
    try std.testing.expectEqual(@as(FileId, 3), files[0].dependencies[1].resolution.resolved);
    try std.testing.expectEqual(@as(FileId, 0), files[1].dependencies[0].resolution.resolved);
    try std.testing.expectEqual(.import, files[2].dependencies[0].kind);
    try std.testing.expectEqual(@as(FileId, 0), files[2].dependencies[0].resolution.resolved);
    try std.testing.expectEqual(@as(FileId, 3), files[2].dependencies[1].resolution.resolved);
    try std.testing.expectEqualSlices(Incoming, &.{
        .{ .from = 1, .dependency = 0 },
        .{ .from = 2, .dependency = 0 },
    }, files[0].incoming);
    try std.testing.expectEqualSlices(Incoming, &.{
        .{ .from = 0, .dependency = 1 },
        .{ .from = 2, .dependency = 1 },
    }, files[3].incoming);

    var reversed = inputs;
    std.mem.reverse(InputFile, &reversed);
    var other = try Snapshot.build(std.testing.allocator, &reversed);
    defer other.deinit();
    try std.testing.expectEqualDeep(files, other.files);
}

test "project snapshot preserves directory intent for terminal dot segments" {
    var snapshot = try Snapshot.build(std.testing.allocator, &.{
        .{ .path = "src/lib.ts", .source = "" },
        .{ .path = "src/lib/index.ts", .source = "" },
        .{ .path = "src/main.ts", .source =
        \\import './lib/.';
        \\export * from './lib/child/..';
        \\import './lib';
        \\import './lib.ts';
        },
    });
    defer snapshot.deinit();
    const files = snapshot.files;

    try std.testing.expectEqualStrings("src/lib.ts", files[0].input.path);
    try std.testing.expectEqualStrings("src/lib/index.ts", files[1].input.path);
    try std.testing.expectEqual(@as(usize, 4), files[2].dependencies.len);
    for (files[2].dependencies, [_]FileId{ 1, 1, 0, 0 }) |dep, target| {
        try std.testing.expectEqual(Dependency.Resolution{ .resolved = target }, dep.resolution);
    }
    try std.testing.expectEqualSlices(Incoming, &.{
        .{ .from = 2, .dependency = 2 },
        .{ .from = 2, .dependency = 3 },
    }, files[0].incoming);
    try std.testing.expectEqualSlices(Incoming, &.{
        .{ .from = 2, .dependency = 0 },
        .{ .from = 2, .dependency = 1 },
    }, files[1].incoming);
}

test "project snapshot retains unresolved and opaque dependencies" {
    var snapshot = try Snapshot.build(std.testing.allocator, &.{.{
        .path = "main.ts",
        .source =
        \\// import './ignored';
        \\const text = "export * from './ignored'";
        \\export { text };
        \\import './missing';
        \\export * from '../outside';
        \\import '@alias/internal';
        \\import '.\x2fescaped';
        \\const lazy = () => import('./missing');
        \\import legacy = require('./missing');
        ,
    }});
    defer snapshot.deinit();
    const file = snapshot.files[0];
    try std.testing.expect(!file.has_parse_errors);
    try std.testing.expectEqual(@as(usize, 6), file.dependencies.len);
    try std.testing.expectEqual(@as(usize, 0), file.incoming.len);
    const deps = file.dependencies;
    try std.testing.expectEqualStrings("./missing", deps[0].specifier.?);
    try std.testing.expectEqual(.missing_from_snapshot, deps[0].resolution);
    try std.testing.expectEqual(.outside_project, deps[1].resolution);
    for (deps[2..]) |dep| try std.testing.expectEqual(.unsupported, dep.resolution);
    try std.testing.expectEqual(.dynamic_import, deps[4].kind);
    try std.testing.expectEqual(.import_equals, deps[5].kind);
}

test "project snapshot validates file identity" {
    try std.testing.expectError(error.InvalidProjectPath, Snapshot.build(std.testing.allocator, &.{
        .{ .path = "../main.ts", .source = "" },
    }));
    try std.testing.expectError(error.DuplicateProjectPath, Snapshot.build(std.testing.allocator, &.{
        .{ .path = "main.ts", .source = "" },
        .{ .path = "./main.ts", .source = "" },
    }));
}

test "project snapshot owns the input bytes and marks parser errors" {
    var source = "import './missing';\nconst = ;".*;
    var snapshot = try Snapshot.build(std.testing.allocator, &.{
        .{ .path = "main.js", .source = &source },
    });
    defer snapshot.deinit();
    @memset(&source, ' ');
    const file = snapshot.files[0];
    try std.testing.expect(file.has_parse_errors);
    try std.testing.expectEqualStrings("import './missing';\nconst = ;", file.input.source);
    try std.testing.expectEqualStrings("./missing", file.dependencies[0].specifier.?);
}
