//! Adjust the parser's references for ESLint consumers before building lint
//! diagnostics or serializing scope data.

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
    var added = false;

    for (refs.items(.kind), refs.items(.symbol_id), refs.items(.scope_id), refs.items(.node_id)) |*kind, *symbol_id, scope_id, node_id| {
        if (kind.* != .type_read) {
            // A type parameter is no value, so this means an outer name.
            if (symbol_id.* == .none or !(kind.isRead() or kind.isWrite()) or symbols.getBindingKind(symbol_id.*) != .type_param) continue;
            if (targets == null) targets = try Targets.init(scratch, tree, sem);
            try left.append(scratch, symbol_id.*);
            symbol_id.* = lookup(sem, &targets.?.values, symbols.getName(symbol_id.*), scope_id);
            continue;
        }
        // es-parser reads the superclass of `class extends C {}` as a type.
        if (isSuperClass(tree, node_id)) {
            kind.* = .read;
            if (symbol_id.* != .none) symbols.markRead(symbol_id.*);
            continue;
        }
        if (symbol_id.* == .none) {
            // The parser now resolves type and value namespaces separately.
            // Keep Ez's fallback when a library type or an unbound signature
            // type parameter shares the name of a value parameter.
            if (node_id == .none or isTopLevel(sem, scope_id) or isTypeofOperand(tree, node_id)) continue;
            const name = tree.nodeName(node_id);
            if (targets == null) targets = try Targets.init(scratch, tree, sem);
            if (!lib_types.has(name) and !try targets.?.isOwnTypeParameter(scratch, tree, node_id, name)) continue;
            const fallback = lookup(sem, &targets.?.values, name, scope_id);
            if (fallback == .none) continue;
            switch (symbols.getBindingKind(fallback)) {
                .parameter, .fn_expr_name => {},
                else => continue,
            }
            symbol_id.* = fallback;
            symbols.markRead(fallback);
            added = true;
            continue;
        }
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
        const found = lookup(sem, &targets.?.by_name, name, scope_id);
        // The name may be a type that has no symbol here. Reporting it as
        // undefined or unused would be wrong, so the reference stays.
        if (found == .none and (lib_types.has(name) or targets.?.type_params.contains(name))) continue;
        // ESLint has one variable for `T` in `<T>(T: T)`, so it is used.
        if (found != .none and symbols.getBindingKind(found) == .type_param and symbols.getScope(found) == symbols.getScope(symbol_id.*)) continue;

        try left.append(scratch, symbol_id.*);
        symbol_id.* = found;
        if (found != .none) symbols.markRead(found);
    }
    if (left.items.len > 0) {
        // A parameter that only a type named is not read.
        const flags = symbols.list.items(.flags);
        for (left.items) |id| flags[id.toInt()].is_read = false;
        for (refs.items(.kind), refs.items(.symbol_id)) |kind, id| {
            if (id != .none and kind.isRead()) symbols.markRead(id);
        }
    }
    if ((added or left.items.len > 0) and sem.ref_by_sym.len > 0) {
        try sortBySymbol(scratch, symbols, refs.items(.symbol_id), @constCast(sem.ref_by_sym));
    }
}

/// Symbols by name and then by scope.
const Names = std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(ScopeId, SymbolId));

fn isTopLevel(sem: *const SemanticResult, scope: ScopeId) bool {
    return switch (sem.scopes.kind(scope)) {
        .global, .module => true,
        else => false,
    };
}

/// The symbol of that name in the nearest scope from `from` outwards.
fn lookup(sem: *const SemanticResult, names: *const Names, name: []const u8, from: ScopeId) SymbolId {
    const scopes = names.get(name) orelse return .none;
    var scope = from;
    while (true) {
        if (scopes.get(scope)) |id| return id;
        const parent = sem.scopes.parent(scope);
        if (!parent.isValid() or parent == scope) return .none;
        scope = parent;
    }
}

const Targets = struct {
    /// The symbols with a type meaning.
    by_name: Names = .empty,
    /// The names of all type parameters. es-parser declares no symbol for those
    /// of methods and of most signatures. Once `parents` is built, each name has
    /// whether a node is in a declaration with that type parameter, true for the
    /// declarations themselves.
    type_params: std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(u32, bool)) = .empty,

    /// Parent of each node, built for the first reference that needs it.
    parents: ?[]const u32 = null,

    /// The parameters, for the type parameters of signatures.
    parameters: Names = .empty,
    /// The symbols with a value meaning.
    values: Names = .empty,

    /// Whether a declaration around `node` has a type parameter of that name.
    fn isOwnTypeParameter(self: *Targets, scratch: std.mem.Allocator, tree: *const Ast, node: es_parser.ast.NodeIndex, name: []const u8) !bool {
        const none = es_parser.parent_builder.NONE;
        if (!self.type_params.contains(name)) return false;
        if (self.parents == null) {
            const parents = try es_parser.parent_builder.buildParentsOnly(tree, scratch);
            for (tree.nodes.items(.tag), tree.nodes.items(.main_token), parents) |tag, token, owner| {
                if (tag != .ts_type_parameter) continue;
                try self.type_params.getPtr(tree.tokenText(token)).?.put(scratch, owner, true);
            }
            self.parents = parents;
        }
        const answers = self.type_params.getPtr(name).?;
        const parents = self.parents.?;
        // es-parser leaves some type nodes without a parent. What is around them
        // is unknown then, so any type parameter of that name counts.
        if (answers.contains(none)) return true;
        var end: u32 = @backingInt(node);
        const answer = while (parents[end] != none) {
            end = parents[end];
            if (answers.get(end)) |known| break known;
        } else end != @backingInt(es_parser.ast.NodeIndex.root);
        // Keep the answer for the nodes passed, so that a deep tree is walked once.
        var passed = parents[@backingInt(node)];
        while (passed != none and passed != end) : (passed = parents[passed]) {
            try answers.put(scratch, passed, answer);
        }
        return answer;
    }

    fn init(scratch: std.mem.Allocator, tree: *const Ast, sem: *const SemanticResult) !Targets {
        const symbols = &sem.symbols;
        var targets: Targets = .{};
        for (0..symbols.count()) |i| {
            const id: SymbolId = @fromBackingInt(@intCast(i));
            switch (symbols.getBindingKind(id)) {
                .type_param, .type_decl, .interface_decl => {},
                else => try add(scratch, &targets.values, symbols, id),
            }
            const names = switch (symbols.getBindingKind(id)) {
                .class_decl, .class_expr_name, .import_binding, .type_import_binding, .implicit_global, .enum_decl, .namespace_decl, .type_decl, .interface_decl => &targets.by_name,
                .type_param => if (isTopLevel(sem, symbols.getScope(id))) continue else &targets.by_name,
                .parameter => &targets.parameters,
                else => continue,
            };
            try add(scratch, names, symbols, id);
        }
        for (tree.nodes.items(.tag), tree.nodes.items(.main_token)) |tag, token| {
            if (tag == .ts_type_parameter) try targets.type_params.put(scratch, tree.tokenText(token), .empty);
        }
        return targets;
    }

    /// Keeps the first symbol of a name in a scope.
    fn add(scratch: std.mem.Allocator, names: *Names, symbols: *const Symbols, id: SymbolId) !void {
        const scopes = try names.getOrPutValue(scratch, symbols.getName(id), .empty);
        _ = try scopes.value_ptr.getOrPutValue(scratch, symbols.getScope(id), id);
    }
};

/// Types of TypeScript's ES libraries that are not values as well, so no-undef
/// has no global for them.
const lib_types = std.StaticStringMap(void).initComptime(.{
    .{"AggregateErrorConstructor"},         .{"ArrayBufferConstructor"},       .{"ArrayBufferLike"},
    .{"ArrayBufferTypes"},                  .{"ArrayBufferView"},              .{"ArrayConstructor"},
    .{"ArrayIterator"},                     .{"ArrayLike"},                    .{"AsyncDisposable"},
    .{"AsyncDisposableStackConstructor"},   .{"AsyncGenerator"},               .{"AsyncGeneratorFunction"},
    .{"AsyncGeneratorFunctionConstructor"}, .{"AsyncIterable"},                .{"AsyncIterableIterator"},
    .{"AsyncIterator"},                     .{"AsyncIteratorObject"},          .{"Awaited"},
    .{"BigInt64ArrayConstructor"},          .{"BigIntConstructor"},            .{"BigIntToLocaleStringOptions"},
    .{"BigUint64ArrayConstructor"},         .{"BooleanConstructor"},           .{"BuiltinIteratorReturn"},
    .{"CallableFunction"},                  .{"Capitalize"},                   .{"ClassAccessorDecoratorContext"},
    .{"ClassAccessorDecoratorResult"},      .{"ClassAccessorDecoratorTarget"}, .{"ClassDecorator"},
    .{"ClassDecoratorContext"},             .{"ClassFieldDecoratorContext"},   .{"ClassGetterDecoratorContext"},
    .{"ClassMemberDecoratorContext"},       .{"ClassMethodDecoratorContext"},  .{"ClassSetterDecoratorContext"},
    .{"ConcatArray"},                       .{"ConstructorParameters"},        .{"DataViewConstructor"},
    .{"DateConstructor"},                   .{"DecoratorContext"},             .{"DecoratorMetadata"},
    .{"DecoratorMetadataObject"},           .{"Disposable"},                   .{"DisposableStackConstructor"},
    .{"ErrorConstructor"},                  .{"ErrorOptions"},                 .{"EvalErrorConstructor"},
    .{"Exclude"},                           .{"Extract"},                      .{"FinalizationRegistryConstructor"},
    .{"FlatArray"},                         .{"Float16ArrayConstructor"},      .{"Float32ArrayConstructor"},
    .{"Float64ArrayConstructor"},           .{"FunctionConstructor"},          .{"Generator"},
    .{"GeneratorFunction"},                 .{"GeneratorFunctionConstructor"}, .{"IArguments"},
    .{"ImportAssertions"},                  .{"ImportAttributes"},             .{"ImportCallOptions"},
    .{"ImportMeta"},                        .{"InstanceType"},                 .{"Int16ArrayConstructor"},
    .{"Int32ArrayConstructor"},             .{"Int8ArrayConstructor"},         .{"Iterable"},
    .{"IterableIterator"},                  .{"IteratorObject"},               .{"IteratorObjectConstructor"},
    .{"IteratorResult"},                    .{"IteratorReturnResult"},         .{"IteratorYieldResult"},
    .{"Lowercase"},                         .{"MapConstructor"},               .{"MapIterator"},
    .{"MethodDecorator"},                   .{"NewableFunction"},              .{"NoInfer"},
    .{"NonNullable"},                       .{"NumberConstructor"},            .{"ObjectConstructor"},
    .{"Omit"},                              .{"OmitThisParameter"},            .{"ParameterDecorator"},
    .{"Parameters"},                        .{"Partial"},                      .{"Pick"},
    .{"PromiseConstructor"},                .{"PromiseConstructorLike"},       .{"PromiseFulfilledResult"},
    .{"PromiseLike"},                       .{"PromiseRejectedResult"},        .{"PromiseSettledResult"},
    .{"PromiseWithResolvers"},              .{"PropertyDecorator"},            .{"PropertyDescriptor"},
    .{"PropertyDescriptorMap"},             .{"PropertyKey"},                  .{"ProxyConstructor"},
    .{"ProxyHandler"},                      .{"RangeErrorConstructor"},        .{"Readonly"},
    .{"ReadonlyArray"},                     .{"ReadonlyMap"},                  .{"ReadonlySet"},
    .{"ReadonlySetLike"},                   .{"Record"},                       .{"ReferenceErrorConstructor"},
    .{"RegExpConstructor"},                 .{"RegExpExecArray"},              .{"RegExpIndicesArray"},
    .{"RegExpMatchArray"},                  .{"RegExpStringIterator"},         .{"Required"},
    .{"ReturnType"},                        .{"SetConstructor"},               .{"SetIterator"},
    .{"SharedArrayBufferConstructor"},      .{"StringConstructor"},            .{"StringIterator"},
    .{"SuppressedErrorConstructor"},        .{"SymbolConstructor"},            .{"SyntaxErrorConstructor"},
    .{"TemplateStringsArray"},              .{"ThisParameterType"},            .{"ThisType"},
    .{"TypeErrorConstructor"},              .{"TypedPropertyDescriptor"},      .{"URIErrorConstructor"},
    .{"Uint16ArrayConstructor"},            .{"Uint32ArrayConstructor"},       .{"Uint8ArrayConstructor"},
    .{"Uint8ClampedArrayConstructor"},      .{"Uncapitalize"},                 .{"Uppercase"},
    .{"WeakKey"},                           .{"WeakKeyTypes"},                 .{"WeakMapConstructor"},
    .{"WeakRefConstructor"},                .{"WeakSetConstructor"},
});

/// `typeof a` means the parameter itself.
fn isTypeofOperand(tree: *const Ast, node: es_parser.ast.NodeIndex) bool {
    const token = tree.nodes.items(.main_token)[@backingInt(node)];
    return token > 0 and tree.tokens.items(.tag)[token - 1] == .kw_typeof;
}

pub fn isLibraryTypeReference(tree: *const Ast, node: es_parser.ast.NodeIndex, name: []const u8) bool {
    // The TypeScript library interface is available independently of the
    // ECMAScript edition that introduces the WeakRef constructor.
    return (lib_types.has(name) or std.mem.eql(u8, name, "WeakRef")) and !isTypeofOperand(tree, node);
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
    var depth: usize = 0;
    while (i > 0) : (i -= 1) {
        switch (tags[i]) {
            .greater_than => depth += 1,
            .less_than => depth -|= 1,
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
