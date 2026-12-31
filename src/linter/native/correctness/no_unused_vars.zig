//! ESLint's `no-unused-vars`, ported from its source. es-parser keeps one
//! symbol per declaration, so the declarations of a name in one scope are first
//! joined into the variable that ESLint's scope analysis would make of them.

const std = @import("std");
const ast = @import("es_parser").ast;
const NodeIndex = ast.NodeIndex;
const Node = ast.Node;
const Span = @import("es_parser").span.Span;
const lint_context = @import("../../lint_context.zig");
const LintContext = lint_context.LintContext;
const OptionPattern = lint_context.OptionPattern;
const inline_disable = @import("../../inline_disable.zig");
const RuleMeta = @import("../rule.zig").RuleMeta;
const symbol_mod = @import("es_parser").symbol;
const BindingKind = symbol_mod.BindingKind;
const SymbolId = symbol_mod.SymbolId;
const ScopeId = @import("es_parser").scope.ScopeId;
const ReferenceId = @import("es_parser").reference.ReferenceId;

pub const meta = RuleMeta{
    .name = "no-unused-vars",
    .category = .correctness,
    .default_severity = .warning,
    .description = "Disallow unused variables",
};

pub const relevant_tags = [_]Node.Tag{};
pub const needs_semantic = true;

pub fn run(_: NodeIndex, _: *const LintContext) void {}

pub fn runOnSymbols(ctx: *const LintContext) void {
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    // Without memory for the analysis there is nothing to report.
    check(ctx, arena.allocator()) catch {};
}

// ── Options ───────────────────────────────────────────────────────

const Pattern = struct { regex: OptionPattern, text: []const u8 };

const Options = struct {
    vars: enum { all, local } = .all,
    args: enum { all, @"after-used", none } = .@"after-used",
    caught_errors: enum { all, none } = .all,
    ignore_rest_siblings: bool = false,
    ignore_class_with_static_init_block: bool = false,
    ignore_using_declarations: bool = false,
    report_used_ignore_pattern: bool = false,
    vars_pattern: ?Pattern = null,
    args_pattern: ?Pattern = null,
    caught_errors_pattern: ?Pattern = null,
    destructured_array_pattern: ?Pattern = null,
};

/// The options of the rule's schema, with the values an enum option takes.
const schema = [_]struct { name: []const u8, kind: enum { choice, boolean, pattern }, values: []const []const u8 = &.{} }{
    .{ .name = "vars", .kind = .choice, .values = &.{ "all", "local" } },
    .{ .name = "varsIgnorePattern", .kind = .pattern },
    .{ .name = "args", .kind = .choice, .values = &.{ "all", "after-used", "none" } },
    .{ .name = "ignoreRestSiblings", .kind = .boolean },
    .{ .name = "argsIgnorePattern", .kind = .pattern },
    .{ .name = "caughtErrors", .kind = .choice, .values = &.{ "all", "none" } },
    .{ .name = "caughtErrorsIgnorePattern", .kind = .pattern },
    .{ .name = "destructuredArrayIgnorePattern", .kind = .pattern },
    .{ .name = "ignoreClassWithStaticInitBlock", .kind = .boolean },
    .{ .name = "ignoreUsingDeclarations", .kind = .boolean },
    .{ .name = "reportUsedIgnorePattern", .kind = .boolean },
};

pub const OptionProblem = struct { option: []const u8 = "", text: []const u8 };

/// What is wrong with the rule's options, for the config check. ESLint rejects
/// the same options, except for the patterns that only ez cannot use.
pub fn optionProblem(options: []const std.json.Value) ?OptionProblem {
    if (options.len == 0) return null;
    if (options.len > 1) return .{ .text = "takes one option" };
    const entries = switch (options[0]) {
        .string => |vars| return if (contains(schema[0].values, vars)) null else .{ .text = "takes \"all\", \"local\" or an object" },
        .object => |object| object,
        else => return .{ .text = "takes \"all\", \"local\" or an object" },
    };
    var iterator = entries.iterator();
    next: while (iterator.next()) |entry| {
        const name = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        for (schema) |option| {
            if (!std.mem.eql(u8, option.name, name)) continue;
            const text: ?[]const u8 = switch (option.kind) {
                .choice => if (value == .string and contains(option.values, value.string)) null else "has an unknown value",
                .boolean => if (value == .bool) null else "must be true or false",
                .pattern => if (value == .string) OptionPattern.problem(value.string) else "must be a string",
            };
            if (text) |t| return .{ .option = option.name, .text = t };
            continue :next;
        }
        return .{ .option = name, .text = "is not an option of this rule" };
    }
    return null;
}

fn contains(values: []const []const u8, value: []const u8) bool {
    for (values) |v| {
        if (std.mem.eql(u8, v, value)) return true;
    }
    return false;
}

fn readOptions(ctx: *const LintContext, arena: std.mem.Allocator) !Options {
    var options: Options = .{};
    const value = value: {
        if (try inline_disable.ruleOptions(arena, ctx.ast.source, ctx.comments, ctx.ast, meta.name)) |values| {
            // Report nothing rather than names the comment may allow.
            if (optionProblem(values) != null) return error.UnusableOptions;
            break :value values[0];
        }
        break :value (ctx.getOptions() orelse return options).*;
    };
    const object = switch (value) {
        .string => |vars| {
            options.vars = std.meta.stringToEnum(@TypeOf(options.vars), vars) orelse .all;
            return options;
        },
        .object => |object| object,
        else => return options,
    };
    readChoice(object, "vars", &options.vars);
    readChoice(object, "args", &options.args);
    readChoice(object, "caughtErrors", &options.caught_errors);
    options.ignore_rest_siblings = readFlag(object, "ignoreRestSiblings");
    options.ignore_class_with_static_init_block = readFlag(object, "ignoreClassWithStaticInitBlock");
    options.ignore_using_declarations = readFlag(object, "ignoreUsingDeclarations");
    options.report_used_ignore_pattern = readFlag(object, "reportUsedIgnorePattern");
    options.vars_pattern = try readPattern(object, arena, "varsIgnorePattern");
    options.args_pattern = try readPattern(object, arena, "argsIgnorePattern");
    options.caught_errors_pattern = try readPattern(object, arena, "caughtErrorsIgnorePattern");
    options.destructured_array_pattern = try readPattern(object, arena, "destructuredArrayIgnorePattern");
    return options;
}

fn readChoice(object: std.json.ObjectMap, key: []const u8, target: anytype) void {
    const value = object.get(key) orelse return;
    if (value == .string) target.* = std.meta.stringToEnum(@TypeOf(target.*), value.string) orelse return;
}

fn readFlag(object: std.json.ObjectMap, key: []const u8) bool {
    const value = object.get(key) orelse return false;
    return value == .bool and value.bool;
}

fn readPattern(object: std.json.ObjectMap, arena: std.mem.Allocator, key: []const u8) !?Pattern {
    const value = object.get(key) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    // The config check rejects these. Without it, report nothing rather than
    // names the pattern may allow.
    if (OptionPattern.problem(value.string) != null) return error.UnusableOptions;
    const regex = try OptionPattern.init(arena, value.string);
    return .{ .regex = regex, .text = try regex.display(arena) };
}

// ── Variables ─────────────────────────────────────────────────────

const Reference = struct {
    /// The identifier.
    node: NodeIndex,
    scope: ScopeId,
    read: bool,
    write: bool,
};

const none: u32 = std.math.maxInt(u32);

const Variable = struct {
    name: []const u8,
    /// None for a name that only a `global` comment declares.
    scope: ScopeId,
    /// The declaration that comes first in the source.
    first: SymbolId = .none,
    /// Head of the list of declarations in `Analysis.next_declaration`.
    declarations: u32 = none,
    ref_start: u32 = 0,
    ref_count: u32 = 0,
    /// Used in a way that no reference shows, as by an `exported` comment.
    marked_used: bool = false,
    /// Where a `global` comment names it, if it has no declaration.
    comment_name: ?Span = null,
};

const Key = struct { scope: ScopeId, name: []const u8 };

const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u64 {
        return std.hash.Wyhash.hash(@intFromEnum(key.scope), key.name);
    }
    pub fn eql(_: KeyContext, a: Key, b: Key) bool {
        return a.scope == b.scope and std.mem.eql(u8, a.name, b.name);
    }
};

const VariableMap = std.HashMapUnmanaged(Key, u32, KeyContext, std.hash_map.default_max_load_percentage);

const Analysis = struct {
    ctx: *const LintContext,
    arena: std.mem.Allocator,
    options: Options,
    variables: std.ArrayList(Variable) = .empty,
    /// By scope and name.
    map: VariableMap = .empty,
    /// The variable of each symbol, or `none`.
    of_symbol: []u32,
    /// Links the declarations of a variable.
    next_declaration: []u32,
    /// The scopes of the method, call and construct signatures of types, by node.
    signatures: std.AutoHashMapUnmanaged(NodeIndex, ScopeId) = .empty,
    /// The scopes of `catch` clauses with a parameter, by node.
    caught: std.AutoHashMapUnmanaged(NodeIndex, ScopeId) = .empty,
    caught_names: std.StringHashMapUnmanaged(void) = .empty,
    /// Grouped by variable, in source order.
    references: []Reference = &.{},

    fn refsOf(self: *const Analysis, variable: *const Variable) []const Reference {
        return self.references[variable.ref_start..][0..variable.ref_count];
    }

    /// The variable that `node` refers to, given the one of es-parser. In
    /// `catch (e) { var e = 1; e; }` that is the parameter for both, not the
    /// `var`.
    fn referenced(self: *const Analysis, node: NodeIndex, variable: u32) u32 {
        const found = self.variables.items[variable];
        if (found.first == .none or self.kindOf(found.first) != .@"var" or !self.caught_names.contains(found.name)) return variable;
        const outer = self.ctx.scopes().nodeId(found.scope);
        var parent = self.ctx.parentOf(node);
        while (parent != .none and parent != outer) : (parent = self.ctx.parentOf(parent)) {
            const scope = self.caught.get(parent) orelse continue;
            if (self.map.get(.{ .scope = scope, .name = found.name })) |caught| return caught;
        }
        return variable;
    }

    /// The variable of that name in `from` or a scope around it.
    fn lookUp(self: *const Analysis, from: ScopeId, name: []const u8) ?u32 {
        const scopes = self.ctx.scopes();
        var scope = from;
        while (scope.isValid()) : (scope = scopes.parent(scope)) {
            if (self.map.get(.{ .scope = scope, .name = name })) |variable| return variable;
        }
        return self.map.get(.{ .scope = .none, .name = name });
    }

    fn kindOf(self: *const Analysis, symbol: SymbolId) BindingKind {
        return self.ctx.symbols().getBindingKind(symbol);
    }

    fn declOf(self: *const Analysis, symbol: SymbolId) NodeIndex {
        return self.ctx.symbols().getDeclNode(symbol);
    }

    fn token(self: *const Analysis, node: NodeIndex) u32 {
        return self.ctx.ast.nodeNameToken(node);
    }
};

fn check(ctx: *const LintContext, arena: std.mem.Allocator) !void {
    // ESLint runs no rules on a file with a syntax error. What the parser skips
    // over may be the use of a variable.
    if (ctx.ast.errors.len > 0) {
        for (ctx.ast.nodes.items(.tag)) |tag| if (tag == .error_node) return;
    }
    const count = ctx.symbols().count();
    var a = Analysis{
        .ctx = ctx,
        .arena = arena,
        .options = try readOptions(ctx, arena),
        .of_symbol = try arena.alloc(u32, count),
        .next_declaration = try arena.alloc(u32, count),
    };
    @memset(a.of_symbol, none);
    @memset(a.next_declaration, none);

    try collectVariables(&a);
    try applyComments(&a);
    try collectReferences(&a);
    try markNamesOutsideTree(&a);
    const last_used = try lastUsedParameters(&a);

    for (a.variables.items) |*variable| {
        if (try isUnused(&a, variable, last_used)) try report(&a, variable);
    }
}

fn collectVariables(a: *Analysis) !void {
    const ctx = a.ctx;
    const symbols = ctx.symbols();
    const scopes = ctx.scopes();
    // Before ES2015, ESLint has no block scopes: a function in a block belongs
    // to the function around it.
    const has_block_scopes = ctx.isTypeScript() or ctx.getEcmaVersion() >= 2015;
    if (ctx.isTypeScript()) for (0..scopes.len()) |i| {
        const scope = ScopeId.fromInt(@intCast(i));
        const node = scopes.nodeId(scope);
        if (node != .none and isSignature(ctx.nodeTag(node))) try a.signatures.put(a.arena, node, scope);
    };

    for (0..symbols.count()) |i| {
        const symbol = SymbolId.fromInt(@intCast(i));
        const kind = symbols.getBindingKind(symbol);
        if (kind == .implicit_global or symbols.isImplicitGlobal(symbol)) continue;
        // ESLint skips the names of function and class expressions.
        if (kind == .fn_expr_name or kind == .class_expr_name) continue;
        var scope = symbols.getScope(symbol);
        const decl = symbols.getDeclNode(symbol);
        if (!scope.isValid() or decl == .none) continue;
        const parent = ctx.parentOf(decl);
        // A class declaration binds its name again inside the class.
        if (kind == .class_decl and parent != .none and scopes.nodeId(scope) == parent) continue;
        // `A` in `namespace A.B {}` declares no variable.
        if (kind == .namespace_decl and parent != .none and ctx.nodeTag(parent) == .member_expr) continue;
        if (kind == .function_decl and !has_block_scopes) scope = scopes.nearestVarScope(scope);
        // es-parser has the type parameters of a signature in the scope around it.
        if (kind == .type_param and a.signatures.count() > 0) scope = a.signatures.get(parent) orelse scope;
        // es-parser gives a function body a scope of its own. ESLint has one scope
        // for the parameters and the body.
        if (scopes.kind(scope) == .block) {
            const outer = scopes.parent(scope);
            if (outer.isValid() and scopes.nearestVarScope(outer) == outer and scopes.nodeId(outer) == ctx.parentOf(scopes.nodeId(scope))) switch (scopes.kind(outer)) {
                .function, .arrow_function => scope = outer,
                else => {},
            };
        }

        const name = symbols.getName(symbol);
        const entry = try a.map.getOrPut(a.arena, .{ .scope = scope, .name = name });
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(a.variables.items.len);
            try a.variables.append(a.arena, .{ .name = name, .scope = scope, .first = symbol });
        }
        const variable = &a.variables.items[entry.value_ptr.*];
        const first_kind = symbols.getBindingKind(variable.first);
        const owner = scopes.nodeId(scope);
        const is_first = if (kind != first_kind and (kind == .type_param or first_kind == .type_param) and owner != .none and isFunction(ctx.nodeTag(owner)))
            // ESLint declares the parameters of a function before its type parameters.
            first_kind == .type_param
        else
            a.token(decl) < a.token(symbols.getDeclNode(variable.first));
        if (is_first) variable.first = symbol;
        a.next_declaration[i] = variable.declarations;
        variable.declarations = @intCast(i);
        a.of_symbol[i] = entry.value_ptr.*;
        if (kind == .catch_param) {
            try a.caught.put(a.arena, scopes.nodeId(scope), scope);
            try a.caught_names.put(a.arena, name, {});
        }
    }
}

/// Reads the `exported` and `global` comments.
fn applyComments(a: *Analysis) !void {
    const ctx = a.ctx;
    var directives = try inline_disable.variableDirectives(a.arena, ctx.ast.source, ctx.comments, ctx.ast);
    const scopes = ctx.scopes();
    // Both are about the global scope, which declarations of a module or a
    // CommonJS file are not in.
    const global = ScopeId.fromInt(0);
    if (scopes.len() == 0) return;

    if (scopes.kind(global) == .global) {
        for (directives.exported.keys()) |name| {
            if (a.map.get(.{ .scope = global, .name = name })) |i| a.variables.items[i].marked_used = true;
        }
    }
    var iterator = directives.globals.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.setting == .off) continue;
        const name = entry.key_ptr.*;
        const key = Key{ .scope = global, .name = name };
        if (scopes.kind(global) == .global and a.map.contains(key)) continue;
        // Keyed by no scope, which no declaration has.
        try a.map.put(a.arena, .{ .scope = .none, .name = name }, @intCast(a.variables.items.len));
        try a.variables.append(a.arena, .{
            .name = name,
            .scope = .none,
            .comment_name = entry.value_ptr.name_span,
            .marked_used = directives.exported.contains(name),
        });
    }
}

// ── References ────────────────────────────────────────────────────

const Entry = struct { variable: u32, token: u32, ref: Reference };

fn collectReferences(a: *Analysis) !void {
    const ctx = a.ctx;
    const symbols = ctx.symbols();
    const table = ctx.references();
    var entries: std.ArrayList(Entry) = .empty;
    try entries.ensureTotalCapacity(a.arena, table.count());

    const has_block_scopes = ctx.isTypeScript() or ctx.getEcmaVersion() >= 2015;
    for (0..table.count()) |i| {
        const id = ReferenceId.fromInt(@intCast(i));
        const node = table.getNode(id);
        if (node == .none) continue;
        const symbol = table.getSymbol(id);
        const scope = table.getScope(id);
        const variable = found: {
            if (symbol == .none or symbols.isImplicitGlobal(symbol)) {
                if (!has_block_scopes) {
                    if (functionInBlock(a, scope, node)) |v| break :found v;
                }
                break :found a.map.get(.{ .scope = .none, .name = nameOf(a, node, symbol) }) orelse continue;
            }
            // es-parser binds a function expression's name in the function's own
            // scope, where a declaration in the body takes its place.
            if (symbols.getBindingKind(symbol) == .fn_expr_name) {
                const v = a.map.get(.{ .scope = symbols.getScope(symbol), .name = symbols.getName(symbol) }) orelse continue;
                const function = ctx.parentOf(symbols.getDeclNode(symbol));
                if (a.kindOf(a.variables.items[v].first) != .parameter and !isInFunctionBody(ctx, node, function)) continue;
                break :found v;
            }
            const v = a.of_symbol[symbol.toInt()];
            // es-parser lets the rest of an interface see the type parameters of
            // a signature.
            if (v != none and symbols.getBindingKind(symbol) == .type_param and symbols.getScope(symbol) != a.variables.items[v].scope) {
                var signature = node;
                while (signature != .none and !a.signatures.contains(signature)) signature = ctx.parentOf(signature);
                break :found a.lookUp(a.signatures.get(signature) orelse scope, symbols.getName(symbol)) orelse continue;
            }
            // `namespace A.B {}` hides the variable `A` from es-parser.
            if (v == none and symbols.getBindingKind(symbol) == .namespace_decl)
                break :found a.lookUp(symbols.getScope(symbol), symbols.getName(symbol)) orelse continue;
            break :found v;
        };
        if (variable == none) continue;
        const kind = table.getKind(id);
        // The implicit read of a JSX factory has the declaration as its node.
        // ESLint's own parser has no such read.
        if (kind == .read and !ctx.isTypeScript() and symbol != .none and symbols.getDeclNode(symbol) == node) continue;
        var read = kind.isRead();
        var write = kind.isWrite();
        // es-parser has only a read for `(x) = 1`, `(x) += 1` and `(x)++`.
        if (!write) switch (parenthesizedTarget(ctx, node)) {
            .none => {},
            .write => {
                read = false;
                write = true;
            },
            .read_write => write = true,
        };
        entries.appendAssumeCapacity(.{
            .variable = a.referenced(node, variable),
            .token = a.token(node),
            .ref = .{ .node = node, .scope = scope, .read = read, .write = write },
        });
    }
    try addMissingReferences(a, &entries);

    // A default value and a `for` loop write to what they declare. es-parser
    // has references only for declarators with an initializer.
    for (a.of_symbol, 0..) |variable, i| {
        if (variable == none) continue;
        const symbol = SymbolId.fromInt(@intCast(i));
        const decl = a.declOf(symbol);
        if (!isWrittenByDeclaration(ctx, a.kindOf(symbol), decl)) continue;
        try entries.append(a.arena, .{ .variable = a.referenced(decl, variable), .token = a.token(decl), .ref = .{
            .node = decl,
            .scope = symbols.getScope(symbol),
            .read = false,
            .write = true,
        } });
    }

    // Group by variable, then put each group in source order.
    for (entries.items) |entry| a.variables.items[entry.variable].ref_count += 1;
    var start: u32 = 0;
    for (a.variables.items) |*variable| {
        variable.ref_start = start;
        start += variable.ref_count;
        variable.ref_count = 0;
    }
    const grouped = try a.arena.alloc(Entry, entries.items.len);
    for (entries.items) |entry| {
        const variable = &a.variables.items[entry.variable];
        grouped[variable.ref_start + variable.ref_count] = entry;
        variable.ref_count += 1;
    }
    for (a.variables.items) |variable| {
        const group = grouped[variable.ref_start..][0..variable.ref_count];
        if (!std.sort.isSorted(Entry, group, {}, isBefore)) std.mem.sort(Entry, group, {}, isBefore);
    }
    const references = try a.arena.alloc(Reference, grouped.len);
    for (references, grouped) |*ref, entry| ref.* = entry.ref;
    a.references = references;
}

/// How `node` is assigned to, if it is in parentheses.
fn parenthesizedTarget(ctx: *const LintContext, node: NodeIndex) enum { none, write, read_write } {
    const outer = ctx.parentOf(node);
    if (outer == .none or ctx.nodeTag(outer) != .grouping_expr) return .none;
    const parent = parentOf(ctx, node);
    if (parent == .none) return .none;
    return switch (ctx.nodeTag(parent)) {
        .prefix_inc, .prefix_dec, .postfix_inc, .postfix_dec => .read_write,
        else => |tag| if (!isAssignment(tag) or ctx.nodeSkipGrouping(ctx.nodeData(parent).lhs) != node)
            .none
        else if (tag == .assign) .write else .read_write,
    };
}

/// es-parser has no references for `async` as an expression, for a JSX element
/// with a name such as `_Icon`, `$` or `É`, and for the `React` of a type-only
/// import, which ESLint takes as used by JSX.
fn addMissingReferences(a: *Analysis, entries: *std.ArrayList(Entry)) !void {
    const ctx = a.ctx;
    var has_async = false;
    var has_component = false;
    var needs_react = false;
    for (a.variables.items) |variable| {
        if (std.mem.eql(u8, variable.name, "async")) has_async = true;
        if (isUncommonComponent(variable.name)) has_component = true;
        if (ctx.isTypeScript() and std.mem.eql(u8, variable.name, "React")) needs_react = true;
    }
    if (!has_async and !has_component and !needs_react) return;

    var known: std.AutoHashMapUnmanaged(NodeIndex, void) = .empty;
    if (has_async) {
        for (entries.items) |entry| try known.put(a.arena, entry.ref.node, {});
        for (0..ctx.symbols().count()) |i| try known.put(a.arena, a.declOf(SymbolId.fromInt(@intCast(i))), {});
    }
    // By node. The scopes that share a node are in order from the outside in.
    var scopes: std.AutoHashMapUnmanaged(NodeIndex, ScopeId) = .empty;
    for (ctx.ast.nodes.items(.tag), 0..) |tag, i| {
        const node: NodeIndex = @enumFromInt(i);
        const name = switch (tag) {
            .identifier => if (has_async and !known.contains(node) and std.mem.eql(u8, ctx.ast.nodeName(node), "async")) "async" else continue,
            .jsx_identifier => name: {
                if (!has_component) continue;
                const text = ctx.tokenText(ctx.nodeMainToken(node));
                const parent = ctx.parentOf(node);
                if (!isUncommonComponent(text) or parent == .none) continue;
                switch (ctx.nodeTag(parent)) {
                    .jsx_opening_element, .jsx_self_closing => break :name text,
                    else => continue,
                }
            },
            .jsx_opening_element, .jsx_self_closing, .jsx_fragment => if (needs_react) "React" else continue,
            else => continue,
        };
        if (scopes.count() == 0) for (0..ctx.scopes().len()) |id| {
            const scope = ScopeId.fromInt(@intCast(id));
            const owner = ctx.scopes().nodeId(scope);
            if (owner != .none) try scopes.put(a.arena, owner, scope);
        };
        var owner = node;
        while (owner != .none and !scopes.contains(owner)) owner = ctx.parentOf(owner);
        const from = scopes.get(owner) orelse continue;
        const variable = a.lookUp(from, name) orelse continue;
        switch (tag) {
            .identifier, .jsx_identifier => {},
            else => {
                a.variables.items[variable].marked_used = true;
                needs_react = false;
                continue;
            },
        }
        const parent = parentOf(ctx, node);
        const assigned = parent != .none and isAssignment(ctx.nodeTag(parent)) and
            ctx.nodeSkipGrouping(ctx.nodeData(parent).lhs) == node;
        try entries.append(a.arena, .{ .variable = variable, .token = a.token(node), .ref = .{
            .node = node,
            .scope = from,
            .read = !assigned or ctx.nodeTag(parent) != .assign,
            .write = assigned,
        } });
    }
}

/// Whether JSX takes `name` as a component though it does not start with A-Z.
/// ESLint excludes lower-case letters beyond ASCII too. This does not, so it can
/// miss an unused variable but does not report a used one.
fn isUncommonComponent(name: []const u8) bool {
    return name.len > 0 and !std.ascii.isAlphabetic(name[0]);
}

/// Marks what is named where es-parser makes no nodes: in the decorators of
/// class members and parameters, and in the `{a}` of JSX text that it reads as
/// a string, as in `<p>don't {a}</p>` in a .tsx file.
fn markNamesOutsideTree(a: *Analysis) !void {
    const tree = a.ctx.ast;
    var names: std.StringHashMapUnmanaged(void) = .empty;

    const tags = tree.tokens.items(.tag);
    var referenced: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(@TypeOf(tags[0]), tags, i, .at_sign)) |at| {
        i = at + 1;
        if (referenced.count() == 0) {
            const table = a.ctx.references();
            for (0..table.count()) |ref| {
                const node = table.getNode(ReferenceId.fromInt(@intCast(ref)));
                if (node != .none) try referenced.put(a.arena, a.token(node), {});
            }
        }
        // The decorators of a class are in the tree.
        if (referenced.contains(@intCast(i))) continue;
        while (i < tags.len and tags[i] != .l_paren) : (i += 2) {
            try names.put(a.arena, a.ctx.tokenText(@intCast(i)), {});
            if (i + 1 >= tags.len or tags[i + 1] != .dot) {
                i += 1;
                break;
            }
        }
        if (i >= tags.len or tags[i] != .l_paren) continue;
        var depth: u32 = 0;
        while (i < tags.len) : (i += 1) switch (tags[i]) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) break;
            },
            else => if (tags[i - 1] != .dot) try names.put(a.arena, a.ctx.tokenText(@intCast(i)), {}),
        };
    }

    if (a.ctx.isTypeScript()) for (tree.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .jsx_text_node) continue;
        const first = a.ctx.nodeMainToken(@enumFromInt(index));
        var end = first + 1;
        while (end < tags.len and tags[end] != .l_brace and tags[end] != .less_than) end += 1;
        const text = tree.source[tree.tokenStart(first)..if (end < tags.len) tree.tokenStart(end) else tree.source.len];
        const brace = std.mem.indexOfScalar(u8, text, '{') orelse continue;
        var words = std.mem.tokenizeAny(u8, text[brace..], " \t\r\n{}()[]<>.,;:?!=+-*/%&|^~'\"`");
        while (words.next()) |word| try names.put(a.arena, word, {});
    };

    if (names.count() == 0) return;
    for (a.variables.items) |*variable| {
        if (names.contains(variable.name)) variable.marked_used = true;
    }
}

fn isBefore(_: void, x: Entry, y: Entry) bool {
    return x.token < y.token;
}

fn nameOf(a: *const Analysis, node: NodeIndex, symbol: SymbolId) []const u8 {
    if (symbol != .none) return a.ctx.symbols().getName(symbol);
    return a.ctx.ast.nodeName(node);
}

/// The ES5 variable of a function declared in a block, for a reference that
/// es-parser left unresolved because it is outside of the block.
fn functionInBlock(a: *const Analysis, from: ScopeId, node: NodeIndex) ?u32 {
    const scopes = a.ctx.scopes();
    var scope = scopes.nearestVarScope(from);
    while (scope.isValid()) : (scope = scopes.outerVarScope(scope)) {
        if (a.map.get(.{ .scope = scope, .name = a.ctx.ast.nodeName(node) })) |variable| return variable;
    }
    return null;
}

fn isInFunctionBody(ctx: *const LintContext, node: NodeIndex, function: NodeIndex) bool {
    const body = ctx.nodeBodyBlock(function);
    return body == .none or ctx.nodeMainToken(node) > ctx.nodeMainToken(body);
}

/// Whether the declaration of `decl` is itself a write that es-parser has no
/// reference for.
fn isWrittenByDeclaration(ctx: *const LintContext, kind: BindingKind, decl: NodeIndex) bool {
    switch (kind) {
        .@"var", .let, .@"const", .parameter, .catch_param => {},
        else => return false,
    }
    var has_default = false;
    var node = decl;
    while (true) {
        const parent = ctx.parentOf(node);
        if (parent == .none) return false;
        switch (ctx.nodeTag(parent)) {
            .assignment_pattern => {
                if (ctx.nodeData(parent).lhs != node) return false;
                has_default = true;
            },
            .rest_element, .shorthand_property, .property, .computed_property, .array_pattern, .object_pattern, .ts_parameter_property => {},
            .declarator => return ctx.nodeData(parent).rhs == .none and
                (has_default or loopBinding(ctx, ctx.parentOf(parent)) != .none),
            else => return has_default,
        }
        node = parent;
    }
}

/// The `for-in` or `for-of` statement that declares `declaration`.
fn loopBinding(ctx: *const LintContext, declaration: NodeIndex) NodeIndex {
    const parent = if (declaration == .none) return .none else ctx.parentOf(declaration);
    if (parent == .none or !isForInOf(ctx.nodeTag(parent))) return .none;
    const data = ctx.ast.extraData(ast.ForInOfData, @intFromEnum(ctx.nodeData(parent).lhs));
    return if (data.binding == declaration) parent else .none;
}

// ── Use ───────────────────────────────────────────────────────────

fn isForInOf(tag: Node.Tag) bool {
    return tag == .for_in_stmt or tag == .for_of_stmt or tag == .for_await_of_stmt;
}

fn isFunction(tag: Node.Tag) bool {
    return switch (tag) {
        .fn_decl, .async_fn_decl, .generator_fn_decl, .async_generator_fn_decl => true,
        else => isFunctionExpression(tag) or isMethod(tag),
    };
}

fn isSignature(tag: Node.Tag) bool {
    return tag == .ts_method_signature or tag == .ts_call_signature or tag == .ts_construct_signature;
}

fn isFunctionExpression(tag: Node.Tag) bool {
    return switch (tag) {
        .fn_expr, .async_fn_expr, .generator_fn_expr, .async_generator_fn_expr, .arrow_fn, .async_arrow_fn => true,
        else => false,
    };
}

/// A method, whose function ESTree has as a node of its own beside the key.
fn isMethod(tag: Node.Tag) bool {
    return switch (tag) {
        .method_def, .computed_method_def, .constructor_def, .getter_def, .computed_getter_def, .setter_def, .computed_setter_def => true,
        else => false,
    };
}

fn isAssignment(tag: Node.Tag) bool {
    return switch (tag) {
        .assign, .add_assign, .sub_assign, .mul_assign, .div_assign, .mod_assign, .exp_assign, .and_assign, .or_assign, .xor_assign, .shl_assign, .shr_assign, .ushr_assign => true,
        else => isLogicalAssignment(tag),
    };
}

fn isLogicalAssignment(tag: Node.Tag) bool {
    return tag == .logical_and_assign or tag == .logical_or_assign or tag == .nullish_assign;
}

/// ESTree has no node for parentheses.
fn parentOf(ctx: *const LintContext, node: NodeIndex) NodeIndex {
    var parent = ctx.parentOf(node);
    while (parent != .none and ctx.nodeTag(parent) == .grouping_expr) parent = ctx.parentOf(parent);
    return parent;
}

/// Whether the leaf `inner` is in `outer`.
fn isInside(ctx: *const LintContext, inner: NodeIndex, outer: NodeIndex) bool {
    const i = outer.toInt();
    if (i < ctx.node_min_toks.len and i < ctx.node_max_toks.len) {
        const token = ctx.nodeMainToken(inner);
        return token >= ctx.node_min_toks[i] and token <= ctx.node_max_toks[i];
    }
    var node = inner;
    while (node != .none) : (node = ctx.parentOf(node)) {
        if (node == outer) return true;
    }
    return false;
}

fn isUnusedExpression(ctx: *const LintContext, expression: NodeIndex) bool {
    var node = expression;
    while (true) {
        const parent = parentOf(ctx, node);
        if (parent == .none) return false;
        switch (ctx.nodeTag(parent)) {
            .expression_stmt => return true,
            .sequence_expr => if (!isLastOfSequence(ctx, parent, node)) return true,
            else => return false,
        }
        node = parent;
    }
}

fn isLastOfSequence(ctx: *const LintContext, sequence: NodeIndex, node: NodeIndex) bool {
    const data = ctx.nodeData(sequence);
    const items = ctx.ast.extraSlice(.{ .start = @intFromEnum(data.lhs), .end = @intFromEnum(data.rhs) });
    if (items.len == 0) return false;
    return ctx.nodeSkipGrouping(@enumFromInt(items[items.len - 1])) == node;
}

fn isInLoop(ctx: *const LintContext, identifier: NodeIndex) bool {
    var node = identifier;
    while (node != .none) : (node = ctx.parentOf(node)) {
        switch (ctx.nodeTag(node)) {
            .for_stmt, .while_stmt, .do_while_stmt => return true,
            else => |tag| {
                if (isForInOf(tag)) return true;
                if (isFunction(tag)) return false;
            },
        }
    }
    return false;
}

/// ESLint `getRhsNode`: the right side of an assignment whose value is only
/// used by later assignments to the same variable.
fn rhsNode(a: *const Analysis, variable: *const Variable, ref: Reference, previous: NodeIndex) NodeIndex {
    const ctx = a.ctx;
    if (previous != .none and isInside(ctx, ref.node, previous)) return previous;
    const parent = parentOf(ctx, ref.node);
    if (parent == .none or !isAssignment(ctx.nodeTag(parent))) return .none;
    if (ctx.nodeSkipGrouping(ctx.nodeData(parent).lhs) != ref.node or !isUnusedExpression(ctx, parent)) return .none;
    if (!isSameVarScope(a, variable, ref) or isInLoop(ctx, ref.node)) return .none;
    return ctx.nodeSkipGrouping(ctx.nodeData(parent).rhs);
}

/// Whether the reference is in the function that declares the variable.
fn isSameVarScope(a: *const Analysis, variable: *const Variable, ref: Reference) bool {
    const scopes = a.ctx.scopes();
    // A `global` comment declares in the global scope, which a module or a
    // CommonJS file has no code in.
    if (!variable.scope.isValid()) return scopes.nearestVarScope(ref.scope).toInt() == 0 and scopes.kind(ScopeId.fromInt(0)) == .global;
    return scopes.nearestVarScope(ref.scope) == scopes.nearestVarScope(variable.scope);
}

/// A step of the walk of `isInStorableFunction`, up from `node`.
const Step = struct { node: NodeIndex, in_function: bool };

/// What `isInStorableFunction` found from the steps it took, so that it walks up
/// a long `x + x + …` once and not once for each `x`.
const StorableSteps = struct {
    known: std.AutoHashMapUnmanaged(Step, struct { rhs: NodeIndex, result: bool }) = .empty,
    path: std.ArrayList(Step) = .empty,
};

/// ESLint `isInsideOfStorableFunction`: the identifier is in a function in
/// `rhs` that may be called later.
fn isInStorableFunction(a: *const Analysis, steps: *StorableSteps, identifier: NodeIndex, rhs: NodeIndex) !bool {
    steps.path.clearRetainingCapacity();
    var step: Step = .{ .node = identifier, .in_function = false };
    const result = while (true) {
        if (steps.known.get(step)) |known| if (known.rhs == rhs) break known.result;
        try steps.path.append(a.arena, step);
        switch (nextStep(a.ctx, step, rhs)) {
            .step => |next| step = next,
            .result => |result| break result,
        }
    };
    for (steps.path.items) |passed| try steps.known.put(a.arena, passed, .{ .rhs = rhs, .result = result });
    return result;
}

fn nextStep(ctx: *const LintContext, step: Step, rhs: NodeIndex) union(enum) { step: Step, result: bool } {
    const node = step.node;
    const tag = ctx.nodeTag(node);
    const parent = ctx.parentOf(node);
    // First to the nearest function. ESTree has the key of a method outside of it.
    if (!step.in_function) {
        if (isFunctionExpression(tag) or (isFunction(tag) and !isMethod(tag)))
            return .{ .step = .{ .node = node, .in_function = true } };
        if (node == rhs or parent == .none) return .{ .result = false };
        if (!isMethod(ctx.nodeTag(parent))) return .{ .step = .{ .node = parent, .in_function = false } };
        if (ctx.nodeData(parent).lhs != node) return .{ .step = .{ .node = parent, .in_function = true } };
        // Go on from the method itself.
        const outer = ctx.parentOf(parent);
        if (parent == rhs or outer == .none) return .{ .result = false };
        return .{ .step = .{ .node = outer, .in_function = false } };
    }
    if (node == rhs or parent == .none) return .{ .result = false };
    switch (ctx.nodeTag(parent)) {
        .grouping_expr => {},
        .sequence_expr => if (!isLastOfSequence(ctx, parent, ctx.nodeSkipGrouping(node))) return .{ .result = false },
        .call_expr, .optional_call_expr, .new_expr => return .{ .result = ctx.nodeData(parent).lhs != node },
        .tagged_template, .yield_expr, .yield_delegate => return .{ .result = true },
        else => |parent_tag| if (isAssignment(parent_tag) or isStatement(ctx, parent)) return .{ .result = true },
    }
    return .{ .step = .{ .node = parent, .in_function = true } };
}

fn isStatement(ctx: *const LintContext, node: NodeIndex) bool {
    return switch (ctx.nodeTag(node)) {
        .ts_enum_decl, .ts_interface_decl, .ts_type_alias_decl, .ts_namespace_decl, .ts_module_decl => true,
        else => {
            const name = ctx.nodeEslintTypeName(node);
            return std.mem.endsWith(u8, name, "Statement") or std.mem.endsWith(u8, name, "Declaration");
        },
    };
}

/// ESLint `isReadForItself`: the read only serves to update the variable.
fn isReadForItself(a: *const Analysis, steps: *StorableSteps, ref: Reference, rhs: NodeIndex) !bool {
    const ctx = a.ctx;
    if (!ref.read) return false;
    const parent = parentOf(ctx, ref.node);
    if (parent != .none) switch (ctx.nodeTag(parent)) {
        .prefix_inc, .prefix_dec, .postfix_inc, .postfix_dec => if (isUnusedExpression(ctx, parent)) return true,
        else => |tag| if (isAssignment(tag) and !isLogicalAssignment(tag) and
            ctx.nodeSkipGrouping(ctx.nodeData(parent).lhs) == ref.node and isUnusedExpression(ctx, parent)) return true,
    };
    return rhs != .none and isInside(ctx, ref.node, rhs) and !try isInStorableFunction(a, steps, ref.node, rhs);
}

/// ESLint `isForInOfRef`: `for (x in y) return`, which only tests for a key.
fn isForInOfReference(ctx: *const LintContext, ref: Reference) bool {
    var target = parentOf(ctx, ref.node);
    if (target == .none) return false;
    if (ctx.nodeTag(target) == .declarator) {
        const declaration = ctx.parentOf(target);
        target = if (declaration == .none) .none else ctx.parentOf(declaration);
    }
    if (target == .none or !isForInOf(ctx.nodeTag(target))) return false;
    var body = ctx.ast.extraData(ast.ForInOfData, @intFromEnum(ctx.nodeData(target).lhs)).body;
    if (body == .none) return false;
    if (ctx.nodeTag(body) == .block_stmt) {
        const data = ctx.nodeData(body);
        const statements = ctx.ast.extraSlice(.{ .start = @intFromEnum(data.lhs), .end = @intFromEnum(data.rhs) });
        if (statements.len == 0) return false;
        body = @enumFromInt(statements[0]);
    }
    return ctx.nodeTag(body) == .return_stmt;
}

/// The function that a declaration names or is initialized with.
fn declaredFunction(a: *const Analysis, symbol: SymbolId) NodeIndex {
    const ctx = a.ctx;
    const parent = ctx.parentOf(a.declOf(symbol));
    if (parent == .none) return .none;
    switch (a.kindOf(symbol)) {
        .function_decl, .function_decl_annex_b => return parent,
        .@"var", .let, .@"const" => {
            const declarator = declaratorOf(ctx, a.declOf(symbol));
            if (declarator == .none) return .none;
            const init = ctx.nodeSkipGrouping(ctx.nodeData(declarator).rhs);
            return if (init != .none and isFunctionExpression(ctx.nodeTag(init))) init else .none;
        },
        else => return .none,
    }
}

fn declaratorOf(ctx: *const LintContext, decl: NodeIndex) NodeIndex {
    var node = decl;
    while (node != .none and ctx.nodeTag(node) != .declarator) node = ctx.parentOf(node);
    return node;
}

fn isUsed(a: *const Analysis, variable: *const Variable) !bool {
    if (variable.marked_used) return true;
    const refs = a.refsOf(variable);
    if (refs.len == 0) return false;

    var functions: std.ArrayList(NodeIndex) = .empty;
    var symbol = variable.declarations;
    while (symbol != none) : (symbol = a.next_declaration[symbol]) {
        const function = declaredFunction(a, SymbolId.fromInt(symbol));
        if (function != .none) try functions.append(a.arena, function);
    }
    const min_tokens = a.ctx.node_min_toks;
    std.mem.sort(NodeIndex, functions.items, min_tokens, startsBefore);

    // Both are in source order, so a reference is in one of the functions that
    // start before it if the last of their ends is behind it.
    var started: usize = 0;
    var functions_end: u32 = 0;
    var steps: StorableSteps = .{};
    var rhs: NodeIndex = .none;
    for (refs) |ref| {
        if (isForInOfReference(a.ctx, ref)) return true;
        const for_itself = try isReadForItself(a, &steps, ref, rhs);
        rhs = rhsNode(a, variable, ref, rhs);
        if (!ref.read or for_itself) continue;
        const token = a.token(ref.node);
        while (started < functions.items.len and min_tokens[functions.items[started].toInt()] <= token) : (started += 1)
            functions_end = @max(functions_end, a.ctx.node_max_toks[functions.items[started].toInt()]);
        if (started > 0 and token <= functions_end) continue;
        return true;
    }
    return false;
}

fn startsBefore(min_tokens: []const u32, x: NodeIndex, y: NodeIndex) bool {
    return min_tokens[x.toInt()] < min_tokens[y.toInt()];
}

// ── The rule ──────────────────────────────────────────────────────

/// For each function scope, the token of the last parameter with a reference, or
/// 0. ESLint does not report the plain parameters before it.
fn lastUsedParameters(a: *const Analysis) ![]const u32 {
    const last = try a.arena.alloc(u32, a.ctx.scopes().len());
    @memset(last, 0);
    if (a.options.args != .@"after-used") return last;
    // By symbol, as a type parameter of the same name can be the variable's first.
    for (a.of_symbol, 0..) |variable, i| {
        const symbol = SymbolId.fromInt(@intCast(i));
        if (variable == none or a.kindOf(symbol) != .parameter) continue;
        const found = a.variables.items[variable];
        if (found.ref_count == 0) continue;
        const slot = &last[found.scope.toInt()];
        slot.* = @max(slot.*, a.token(a.declOf(symbol)));
    }
    return last;
}

fn isArrayElement(ctx: *const LintContext, identifier: NodeIndex) bool {
    const parent = parentOf(ctx, identifier);
    return parent != .none and ctx.nodeTag(parent) == .array_pattern;
}

const Group = enum { array, caught_error, argument, variable };

/// ESLint `defToVariableType`.
fn groupOf(a: *const Analysis, variable: *const Variable) Group {
    if (a.options.destructured_array_pattern != null and isArrayElement(a.ctx, a.declOf(variable.first))) return .array;
    return switch (a.kindOf(variable.first)) {
        .catch_param => .caught_error,
        .parameter => .argument,
        else => .variable,
    };
}

fn patternOf(options: *const Options, group: Group) ?*const Pattern {
    const pattern = switch (group) {
        .array => &options.destructured_array_pattern,
        .caught_error => &options.caught_errors_pattern,
        .argument => &options.args_pattern,
        .variable => &options.vars_pattern,
    };
    return if (pattern.*) |*p| p else null;
}

/// Whether the ignore pattern of `group` covers the variable. Reports it if it
/// is used and `reportUsedIgnorePattern` is on.
fn isIgnored(a: *const Analysis, variable: *const Variable, group: Group) !bool {
    const pattern = patternOf(&a.options, group) orelse return false;
    // A name too long to test may be allowed, so it is not reported.
    const matches = pattern.regex.matches(variable.name) orelse return true;
    if (!matches) return false;
    if (a.options.report_used_ignore_pattern and try isUsed(a, variable)) {
        const what = switch (group) {
            .array => "elements of array destructuring",
            .caught_error => "caught errors",
            .argument => "args",
            .variable => "vars",
        };
        const additional = try std.fmt.allocPrint(a.arena, ". Used {s} must not match {s}", .{ what, pattern.text });
        a.ctx.reportSpanWithMessageIdAndData(nameSpan(a, a.declOf(variable.first)), "usedIgnoredVar", &.{
            .{ .key = "varName", .val = variable.name },
            .{ .key = "additional", .val = additional },
        });
    }
    return true;
}

/// ESLint `collectUnusedVariables`, for one variable.
fn isUnused(a: *const Analysis, variable: *const Variable, last_used: []const u32) !bool {
    const ctx = a.ctx;
    const options = &a.options;
    if (options.vars == .local and (!variable.scope.isValid() or ctx.scopes().kind(variable.scope) == .global)) return false;
    if (variable.marked_used and !options.report_used_ignore_pattern) return false;
    if (variable.first == .none) return !try isUsed(a, variable);

    const decl = a.declOf(variable.first);
    if (options.destructured_array_pattern != null) {
        const is_element = isArrayElement(ctx, decl) or for (a.refsOf(variable)) |ref| {
            if (isArrayElement(ctx, ref.node)) break true;
        } else false;
        if (is_element and try isIgnored(a, variable, .array)) return false;
    }
    switch (a.kindOf(variable.first)) {
        .catch_param => {
            if (options.caught_errors == .none or try isIgnored(a, variable, .caught_error)) return false;
        },
        .parameter => {
            const function = ctx.scopes().nodeId(variable.scope);
            if (function != .none) switch (ctx.nodeTag(function)) {
                .setter_def, .computed_setter_def => return false,
                else => {},
            };
            if (options.args == .none or try isIgnored(a, variable, .argument)) return false;
            const parent = ctx.parentOf(decl);
            if (options.args == .@"after-used" and parent != .none and isFunction(ctx.nodeTag(parent))) {
                if (last_used[variable.scope.toInt()] > a.token(decl)) return false;
            }
        },
        else => |kind| {
            if (kind == .class_decl and options.ignore_class_with_static_init_block and hasStaticBlock(ctx, ctx.parentOf(decl))) return false;
            if (try isIgnored(a, variable, .variable)) return false;
        },
    }
    if (try isUsed(a, variable) or isExported(a, variable.first)) return false;
    if (options.ignore_using_declarations and isUsingDeclaration(a, variable.first)) return false;
    return !(options.ignore_rest_siblings and hasRestSibling(a, variable));
}

fn hasStaticBlock(ctx: *const LintContext, class: NodeIndex) bool {
    if (class == .none or ctx.nodeTag(class) != .class_decl) return false;
    const body = ctx.ast.extraData(ast.ClassData, @intFromEnum(ctx.nodeData(class).lhs)).body;
    if (body == .none) return false;
    const data = ctx.nodeData(body);
    for (ctx.ast.extraSlice(.{ .start = @intFromEnum(data.lhs), .end = @intFromEnum(data.rhs) })) |member| {
        if (ctx.nodeTag(@enumFromInt(member)) == .static_block) return true;
    }
    return false;
}

/// The declaration statement around a declared name.
fn declarationOf(a: *const Analysis, symbol: SymbolId) NodeIndex {
    const ctx = a.ctx;
    const decl = a.declOf(symbol);
    return switch (a.kindOf(symbol)) {
        .@"var", .let, .@"const" => blk: {
            const declarator = declaratorOf(ctx, decl);
            break :blk if (declarator == .none) .none else ctx.parentOf(declarator);
        },
        .enum_decl => decl,
        else => ctx.parentOf(decl),
    };
}

fn isExported(a: *const Analysis, symbol: SymbolId) bool {
    switch (a.kindOf(symbol)) {
        .parameter, .catch_param, .type_param, .enum_member => return false,
        .import_binding, .type_import_binding => {
            // `export import a = b.c`
            var node = a.declOf(symbol);
            while (node != .none and a.ctx.nodeTag(node) != .import_decl) node = a.ctx.parentOf(node);
            const parent = if (node == .none) return false else a.ctx.parentOf(node);
            return parent != .none and a.ctx.nodeTag(parent) == .export_named;
        },
        else => {},
    }
    const declaration = declarationOf(a, symbol);
    const parent = if (declaration == .none) return false else a.ctx.parentOf(declaration);
    if (parent == .none) return false;
    return switch (a.ctx.nodeTag(parent)) {
        .export_named, .export_default_expr, .export_default_fn, .export_default_class => true,
        else => false,
    };
}

/// es-parser has `using` declarations as `const` ones.
fn isUsingDeclaration(a: *const Analysis, symbol: SymbolId) bool {
    if (a.kindOf(symbol) != .@"const") return false;
    const declaration = declarationOf(a, symbol);
    if (declaration == .none) return false;
    const keyword = a.ctx.tokenText(a.ctx.nodeMainToken(declaration));
    return std.mem.eql(u8, keyword, "using") or std.mem.eql(u8, keyword, "await");
}

fn hasRestSibling(a: *const Analysis, variable: *const Variable) bool {
    var symbol = variable.declarations;
    while (symbol != none) : (symbol = a.next_declaration[symbol]) {
        if (isBesideRest(a.ctx, a.declOf(SymbolId.fromInt(symbol)))) return true;
    }
    for (a.refsOf(variable)) |ref| {
        if (isBesideRest(a.ctx, ref.node)) return true;
    }
    return false;
}

fn isBesideRest(ctx: *const LintContext, identifier: NodeIndex) bool {
    const property = parentOf(ctx, identifier);
    if (property == .none) return false;
    switch (ctx.nodeTag(property)) {
        .property, .shorthand_property, .computed_property => {},
        else => return false,
    }
    const pattern = ctx.parentOf(property);
    if (pattern == .none or ctx.nodeTag(pattern) != .object_pattern) return false;
    const data = ctx.nodeData(pattern);
    const properties = ctx.ast.extraSlice(.{ .start = @intFromEnum(data.lhs), .end = @intFromEnum(data.rhs) });
    return properties.len > 0 and ctx.nodeTag(@enumFromInt(properties[properties.len - 1])) == .rest_element;
}

fn nameSpan(a: *const Analysis, node: NodeIndex) Span {
    const token = a.token(node);
    return .{ .start = a.ctx.ast.tokenStart(token), .end = a.ctx.tokenEnd(token) };
}

fn report(a: *const Analysis, variable: *const Variable) !void {
    var span: Span = undefined;
    var is_written = false;
    var additional: []const u8 = "";
    if (variable.first == .none) {
        span = variable.comment_name orelse return;
    } else {
        span = nameSpan(a, a.declOf(variable.first));
        // At the last write in the same function.
        for (a.refsOf(variable)) |ref| {
            if (!ref.write) continue;
            is_written = true;
            if (isSameVarScope(a, variable, ref)) span = nameSpan(a, ref.node);
        }
        const group = groupOf(a, variable);
        if (patternOf(&a.options, group)) |pattern| {
            const what = switch (group) {
                .array => "elements of array destructuring",
                .caught_error => "caught errors",
                .argument => "args",
                .variable => "vars",
            };
            additional = try std.fmt.allocPrint(a.arena, ". Allowed unused {s} must match {s}", .{ what, pattern.text });
        }
    }
    a.ctx.reportSpanWithMessageIdAndData(span, "unusedVar", &.{
        .{ .key = "varName", .val = variable.name },
        .{ .key = "action", .val = if (is_written) "assigned a value" else "defined" },
        .{ .key = "additional", .val = additional },
    });
}
