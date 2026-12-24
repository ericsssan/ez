//! es-parser resolves a type reference to a parameter of the same name, as in
//! `(T: number): T => 0` (ericsssan/es-parser#150). For typescript-eslint a type
//! reference never means a parameter, so this moves it to the next symbol of that
//! name with a type meaning. Run it on a semantic result before anything reads
//! its references.

const std = @import("std");
const es_parser = @import("es_parser");
const Ast = es_parser.ast.Ast;
const SemanticResult = es_parser.semantic.SemanticResult;
const Refs = @FieldType(SemanticResult, "references");
const Symbols = @FieldType(SemanticResult, "symbols");
const SymbolId = std.meta.Child(@TypeOf(@as(Refs, undefined).list.items(.symbol_id)));
const ScopeId = std.meta.Child(@TypeOf(@as(Refs, undefined).list.items(.scope_id)));

pub fn rebind(allocator: std.mem.Allocator, tree: *const Ast, sem: *SemanticResult) std.mem.Allocator.Error!void {
    const refs = sem.references.list.slice();
    const symbols = &sem.symbols;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // Built for the first reference to move.
    var targets: ?Targets = null;
    var left: std.ArrayList(SymbolId) = .empty;

    for (refs.items(.kind), refs.items(.symbol_id), refs.items(.scope_id), refs.items(.node_id)) |*kind, *symbol_id, scope_id, node_id| {
        if (kind.* != .type_read) continue;
        // es-parser reads the superclass of `class extends C {}` as a type.
        if (isSuperClass(tree, node_id)) {
            kind.* = .read;
            if (symbol_id.* != .none) symbols.markRead(symbol_id.*);
            continue;
        }
        if (symbol_id.* == .none) continue;
        const binding = symbols.getBindingKind(symbol_id.*);
        // es-parser declares the type parameters of signatures in the top-level scope.
        const leaked = binding == .type_param and isTopLevel(sem, symbols.getScope(symbol_id.*));
        // Like a parameter, the name of a function expression is only a value.
        if (binding != .parameter and binding != .fn_expr_name and !leaked) continue;
        if (isTypeofOperand(tree, node_id)) continue;

        if (targets == null) targets = try Targets.init(scratch, tree, sem);
        const name = symbols.getName(symbol_id.*);
        if (leaked) {
            // ESLint has one variable for `T` in `<T>(T: T): T`, so both are used.
            // The type of the parameter itself stays, the others are its uses.
            if (isOwnType(tree, node_id, name)) continue;
            const scopes = targets.?.parameters.get(name) orelse continue;
            const parameter = scopes.get(scope_id) orelse continue;
            try left.append(scratch, symbol_id.*);
            symbol_id.* = parameter;
            symbols.markRead(parameter);
            continue;
        }
        var found: SymbolId = .none;
        if (targets.?.by_name.get(name)) |scopes| {
            var scope = scope_id;
            while (true) {
                if (scopes.get(scope)) |id| {
                    found = id;
                    break;
                }
                const parent = sem.scopes.parent(scope);
                if (!parent.isValid() or parent == scope) break;
                scope = parent;
            }
        }
        // The name may be a type that has no symbol here. Reporting it as
        // undefined or unused would be wrong, so the reference stays.
        if (found == .none and (lib_types.has(name) or targets.?.type_params.contains(name))) continue;
        // ESLint has one variable for `T` in `<T>(T: T)`, so it is used.
        if (found != .none and symbols.getBindingKind(found) == .type_param and symbols.getScope(found) == symbols.getScope(symbol_id.*)) continue;

        try left.append(scratch, symbol_id.*);
        symbol_id.* = found;
        if (found != .none) symbols.markRead(found);
    }
    if (left.items.len == 0) return;

    // A parameter that only a type named is not read.
    const flags = symbols.list.items(.flags);
    for (left.items) |id| flags[id.toInt()].is_read = false;
    for (refs.items(.kind), refs.items(.symbol_id)) |kind, id| {
        if (id != .none and kind.isRead()) symbols.markRead(id);
    }
    if (sem.ref_by_sym.len > 0) try sortBySymbol(scratch, symbols, refs.items(.symbol_id), @constCast(sem.ref_by_sym));
}

/// Symbols by name and then by scope.
const Names = std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(ScopeId, SymbolId));

fn isTopLevel(sem: *const SemanticResult, scope: ScopeId) bool {
    return switch (sem.scopes.kind(scope)) {
        .global, .module => true,
        else => false,
    };
}

const Targets = struct {
    /// The symbols with a type meaning.
    by_name: Names = .empty,
    /// The names of all type parameters. es-parser declares no symbol for those
    /// of methods and of most signatures.
    type_params: std.StringHashMapUnmanaged(void) = .empty,

    /// The parameters, for the type parameters of signatures.
    parameters: Names = .empty,

    fn init(scratch: std.mem.Allocator, tree: *const Ast, sem: *const SemanticResult) !Targets {
        const symbols = &sem.symbols;
        var targets: Targets = .{};
        for (0..symbols.count()) |i| {
            const id: SymbolId = @fromBackingInt(@intCast(i));
            const names = switch (symbols.getBindingKind(id)) {
                .class_decl, .class_expr_name, .import_binding, .type_import_binding, .implicit_global, .enum_decl, .namespace_decl, .type_decl, .interface_decl => &targets.by_name,
                .type_param => if (isTopLevel(sem, symbols.getScope(id))) continue else &targets.by_name,
                .parameter => &targets.parameters,
                else => continue,
            };
            const scopes = try names.getOrPutValue(scratch, symbols.getName(id), .empty);
            _ = try scopes.value_ptr.getOrPutValue(scratch, symbols.getScope(id), id);
        }
        for (tree.nodes.items(.tag), tree.nodes.items(.main_token)) |tag, token| {
            if (tag == .ts_type_parameter) try targets.type_params.put(scratch, tree.tokenText(token), {});
        }
        return targets;
    }
};

/// Types of TypeScript's default libraries that are not values as well, so
/// no-undef has no global for them.
const lib_types = std.StaticStringMap(void).initComptime(.{
    .{"ArrayLike"},               .{"AsyncIterable"},        .{"AsyncIterableIterator"}, .{"AsyncIterator"},
    .{"Awaited"},                 .{"Capitalize"},           .{"ConcatArray"},           .{"ConstructorParameters"},
    .{"Exclude"},                 .{"Extract"},              .{"FlatArray"},             .{"Generator"},
    .{"InstanceType"},            .{"Iterable"},             .{"IterableIterator"},      .{"IteratorResult"},
    .{"Lowercase"},               .{"NoInfer"},              .{"NonNullable"},           .{"Omit"},
    .{"OmitThisParameter"},       .{"Parameters"},           .{"Partial"},               .{"Pick"},
    .{"PromiseLike"},             .{"PropertyKey"},          .{"ReadonlyArray"},         .{"ReadonlyMap"},
    .{"ReadonlySet"},             .{"Readonly"},             .{"Record"},                .{"Required"},
    .{"ReturnType"},              .{"TemplateStringsArray"}, .{"ThisParameterType"},     .{"ThisType"},
    .{"TypedPropertyDescriptor"}, .{"Uncapitalize"},         .{"Uppercase"},
});

/// `typeof a` means the parameter itself.
fn isTypeofOperand(tree: *const Ast, node: es_parser.ast.NodeIndex) bool {
    const token = tree.nodes.items(.main_token)[@backingInt(node)];
    return token > 0 and tree.tokens.items(.tag)[token - 1] == .kw_typeof;
}

/// The second `name` in `name: name`.
fn isOwnType(tree: *const Ast, node: es_parser.ast.NodeIndex, name: []const u8) bool {
    const token = tree.nodes.items(.main_token)[@backingInt(node)];
    return token > 1 and tree.tokens.items(.tag)[token - 1] == .colon and std.mem.eql(u8, tree.tokenText(token - 2), name);
}

/// The `C` of `class extends C` or `class Name<T> extends C`.
fn isSuperClass(tree: *const Ast, node: es_parser.ast.NodeIndex) bool {
    const tags = tree.tokens.items(.tag);
    const token = tree.nodes.items(.main_token)[@backingInt(node)];
    if (token < 2 or tags[token - 1] != .kw_extends) return false;
    var i = token - 2;
    var depth: i32 = 0;
    while (i > 0) : (i -= 1) {
        switch (tags[i]) {
            .greater_than => depth += 1,
            .greater_greater => depth += 2,
            .greater_greater_greater => depth += 3,
            .less_than => depth -= 1,
            else => if (depth == 0) break,
        }
    }
    return tags[i] == .kw_class or (i > 0 and tags[i - 1] == .kw_class);
}

/// Lists the references of each symbol again, as es-parser's `buildRefRanges` does.
fn sortBySymbol(scratch: std.mem.Allocator, symbols: *Symbols, ids: []const SymbolId, out: anytype) !void {
    const count = symbols.count();
    // The last bucket holds the unresolved references.
    const next = try scratch.alloc(u32, count + 1);
    @memset(next, 0);
    for (ids) |id| next[if (id == .none) count else id.toInt()] += 1;
    var start: u32 = 0;
    for (next, 0..) |*slot, i| {
        const length = slot.*;
        slot.* = start;
        if (i < count) symbols.setRefRange(@fromBackingInt(@intCast(i)), .{ .start = start, .end = start + length });
        start += length;
    }
    for (ids, 0..) |id, ref| {
        const bucket = if (id == .none) count else id.toInt();
        out[next[bucket]] = @fromBackingInt(@intCast(ref));
        next[bucket] += 1;
    }
}
