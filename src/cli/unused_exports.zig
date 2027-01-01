//! Closed-project rule for locally declared exports in explicitly internal ES modules.
const std = @import("std");
const escaped = @import("lint_output.zig").escaped;
const ColumnIndex = @import("../column_index.zig").ColumnIndex;
const parser = @import("es_parser");
const graph = @import("../project_graph.zig");
const cache = @import("unused_exports_cache.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Ast = parser.ast.Ast;
const Node = parser.ast.NodeIndex;

const Manifest = struct {
    files: []const struct {
        path: []const u8,
        internal: bool = false,
    },
};

const Export = struct { name: []const u8, offset: u32 };

const Module = struct {
    exports: std.ArrayList(Export) = .empty,
    used: std.StringHashMapUnmanaged(void) = .empty,
    all_used: bool = false,
};

pub fn run(gpa: Allocator, io: Io, manifest_path: []const u8, cache_path: ?[]const u8, stdout: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cwd = Io.Dir.cwd();
    const manifest_text = try cwd.readFileAlloc(io, manifest_path, allocator, .limited(1024 * 1024));
    const manifest = try std.json.parseFromSliceLeaky(Manifest, allocator, manifest_text, .{});
    if (manifest.files.len == 0) return error.EmptyProject;

    const root = std.fs.path.dirname(manifest_path) orelse ".";
    const inputs = try allocator.alloc(graph.InputFile, manifest.files.len);
    for (manifest.files, inputs) |file, *input| {
        if (std.fs.path.isAbsolutePosix(file.path) or std.mem.indexOfAny(u8, file.path, "\\:\x00") != null)
            return error.InvalidProjectPath;
        const path = try std.fs.path.resolveAllocPosix(allocator, &.{file.path});
        if (std.mem.eql(u8, path, "..") or std.mem.startsWith(u8, path, "../"))
            return error.InvalidProjectPath;
        if (parser.token.Language.fromExtension(path) == null) return error.UnsupportedSourceFile;
        const disk_path = try std.fs.path.join(allocator, &.{ root, path });
        input.* = .{
            .path = path,
            .source = cwd.readFileAlloc(io, disk_path, allocator, .limited(10 * 1024 * 1024)) catch |err| {
                std.debug.print("ez: cannot read project source '{f}': {}\n", .{ escaped(disk_path), err });
                return 2;
            },
            .entry = !file.internal,
        };
    }
    const path = cache_path orelse return check(gpa, inputs, stdout);
    const dir = cwd.openDir(io, path, .{}) catch return check(gpa, inputs, stdout);
    defer dir.close(io);
    const fingerprint = cache.key(inputs);
    if (cache.load(allocator, io, dir, fingerprint)) |output| {
        try stdout.writeAll(output);
        return @intFromBool(output.len != 0);
    }

    const buffer = allocator.alloc(u8, cache.max_output) catch return check(gpa, inputs, stdout);
    defer allocator.free(buffer);
    var capture = Io.Writer.fixed(buffer);
    const status = check(gpa, inputs, &capture) catch |err| switch (err) {
        // Oversized output is still emitted by the ordinary check.
        error.WriteFailed => return check(gpa, inputs, stdout),
        else => return err,
    };
    const output = capture.buffered();
    try stdout.writeAll(output);
    cache.save(io, dir, fingerprint, output) catch {};
    return status;
}

fn check(gpa: Allocator, inputs: []const graph.InputFile, stdout: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var snapshot = try graph.Snapshot.build(gpa, inputs);
    defer snapshot.deinit();

    for (snapshot.files) |file| {
        if (file.has_parse_errors) return 0;
        for (file.dependencies) |dep| {
            if (dep.resolution != .resolved) return 0;
        }
    }
    const modules = try allocator.alloc(Module, snapshot.files.len);
    @memset(modules, .{});
    for (snapshot.files, modules) |file, *module| {
        if (!try collect(gpa, allocator, file, module, modules)) return 0;
    }

    var status: u8 = 0;
    for (snapshot.files, modules) |file, module| {
        if (file.input.entry or module.all_used) continue;
        var lines = ColumnIndex.init(gpa, file.input.source, &.{});
        defer lines.deinit();
        for (module.exports.items) |item| {
            if (module.used.contains(item.name)) continue;
            const loc = lines.locate(item.offset);
            try stdout.print("{f}:{d}:{d}: error(no-unused-exports): Export '{f}' is unused.\n", .{
                escaped(file.input.path), loc.line + 1, loc.column + 1, escaped(item.name),
            });
            status = 1;
        }
    }
    return status;
}

fn collect(gpa: Allocator, allocator: Allocator, file: graph.File, module: *Module, modules: []Module) !bool {
    const source = file.input.source;
    const lang = parser.token.Language.fromExtension(file.input.path).?;
    const extension = std.fs.path.extension(file.input.path);
    if (std.mem.eql(u8, extension, ".cjs") or std.mem.eql(u8, extension, ".cts")) return false;
    var lex = try parser.Lexer.tokenizeWithOptions(gpa, source, lang, true);
    defer lex.deinit(gpa);
    const tags = lex.tokens.items(.tag);
    if (std.mem.indexOfScalar(parser.token.Tag, tags, .invalid) != null) return false;
    // The parser can represent a TS import type without a distinct import node.
    for (tags[0 .. tags.len - 1], tags[1..]) |tag, next| {
        if (tag == .kw_import and (next == .l_paren or next == .dot)) return false;
    }
    for (lex.comment_starts, lex.comment_ends) |start, end| {
        const comment = source[start..end];
        if ((std.mem.startsWith(u8, comment, "/**") and std.mem.indexOf(u8, comment, "import") != null) or
            (std.mem.startsWith(u8, comment, "///") and std.mem.indexOf(u8, comment, "<reference") != null))
            return false;
    }
    var tree = try parser.Parser.parseWithOptions(gpa, source, lex.tokens.slice(), .{
        .language = lang,
        .is_module = true,
    });
    defer tree.deinit(gpa);

    var static_count: usize = 0;
    for (tree.nodes.items(.tag), tree.nodes.items(.main_token)) |tag, token| {
        switch (tag) {
            .import_decl, .export_named_from, .export_all => static_count += 1,
            .ts_import_type, .ts_module_decl, .import_meta, .jsx_element, .jsx_self_closing, .jsx_fragment => return false,
            .identifier, .property_ident => {
                const name = tree.tokenText(token);
                for ([_][]const u8{ "require", "module", "exports", "eval", "Function" }) |opaque_name| {
                    if (std.mem.eql(u8, name, opaque_name)) return false;
                }
                if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
            },
            else => {},
        }
    }
    // The snapshot records static declarations at the root. A nested declaration
    // must not silently disappear from this check.
    if (static_count != file.dependencies.len) return false;

    var dependency_index: usize = 0;
    const root = tree.nodeData(.root);
    for (tree.extraSlice(.{ .start = root.lhs.toInt(), .end = root.rhs.toInt() })) |raw| {
        const node = Node.fromInt(raw);
        const tag = tree.nodeTag(node);
        const data = tree.nodeData(node);
        switch (tag) {
            .import_decl, .export_named_from, .export_all => {
                const dep = file.dependencies[dependency_index];
                dependency_index += 1;
                const target = &modules[dep.resolution.resolved];
                const literal = if (tag == .export_all) data.lhs else tree.extraData(parser.ast.ImportData, data.lhs.toInt()).source;
                const after_literal = tree.nodeMainToken(literal) + 1;
                if (tree.tokenTag(after_literal) == .kw_with or
                    std.mem.eql(u8, tree.tokenText(after_literal), "assert")) return false;
                if (tag == .export_all) {
                    target.all_used = true;
                    continue;
                }
                const specs = tree.extraData(parser.ast.ImportData, data.lhs.toInt());
                for (tree.extraSlice(.{ .start = specs.specifiers_start, .end = specs.specifiers_end })) |spec_raw| {
                    const spec = Node.fromInt(spec_raw);
                    switch (tree.nodeTag(spec)) {
                        .import_default_specifier => try target.used.put(allocator, "default", {}),
                        .import_specifier, .export_specifier => {
                            const name_token = tree.nodeMainToken(tree.nodeData(spec).lhs);
                            // Quoted names can contain escapes. Treat their target like a namespace.
                            if (tree.tokenTag(name_token) == .string_literal) {
                                target.all_used = true;
                            } else {
                                try target.used.put(allocator, tree.tokenText(name_token), {});
                            }
                        },
                        else => target.all_used = true,
                    }
                }
            },
            .export_named => {
                if (tree.tokenTag(tree.nodeMainToken(node) + 1) == .equal) return false;
                if (file.input.entry) continue;
                if (data.rhs == .none) {
                    try collectDeclaration(allocator, &tree, data.lhs, module);
                } else {
                    for (tree.extraSlice(.{ .start = data.lhs.toInt(), .end = data.rhs.toInt() })) |spec_raw| {
                        const spec = tree.nodeData(Node.fromInt(spec_raw));
                        try addExport(allocator, &tree, if (spec.rhs == .none) spec.lhs else spec.rhs, module);
                    }
                }
            },
            .export_default_expr, .export_default_fn, .export_default_class => {
                const next_token = tree.nodeMainToken(node) + 1;
                if (tree.tokenTag(next_token) != .kw_default) return false;
                if (!file.input.entry) try module.exports.append(allocator, .{
                    .name = "default",
                    .offset = tree.tokenStart(next_token),
                });
            },
            else => {},
        }
    }
    return true;
}

fn collectDeclaration(allocator: Allocator, tree: *const Ast, decl: Node, module: *Module) !void {
    const data = tree.nodeData(decl);
    switch (tree.nodeTag(decl)) {
        .var_decl, .let_decl, .const_decl => {
            for (tree.extraSlice(.{ .start = data.lhs.toInt(), .end = data.rhs.toInt() })) |raw| {
                const binding = tree.nodeData(Node.fromInt(raw)).lhs;
                if (tree.nodeTag(binding) == .identifier) try addExport(allocator, tree, binding, module);
            }
        },
        .fn_decl, .async_fn_decl, .generator_fn_decl, .async_generator_fn_decl => try addExport(allocator, tree, tree.extraData(parser.ast.FnData, data.lhs.toInt()).name, module),
        .class_decl => try addExport(allocator, tree, tree.extraData(parser.ast.ClassData, data.lhs.toInt()).name, module),
        else => {},
    }
}

fn addExport(allocator: Allocator, tree: *const Ast, node: Node, module: *Module) !void {
    if (node == .none) return;
    const token = tree.nodeMainToken(node);
    if (tree.tokenTag(token) == .string_literal) return;
    try module.exports.append(allocator, .{ .name = tree.tokenText(token), .offset = tree.tokenStart(token) });
}
