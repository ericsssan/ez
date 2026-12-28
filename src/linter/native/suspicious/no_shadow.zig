const std = @import("std");
const ColumnIndex = @import("../../../column_index.zig").ColumnIndex;
const ast = @import("es_parser").ast;
const NodeIndex = ast.NodeIndex;
const Node = ast.Node;
const Span = @import("es_parser").span.Span;
const LintContext = @import("../../lint_context.zig").LintContext;
const RuleMeta = @import("../rule.zig").RuleMeta;
const symbol_mod = @import("es_parser").symbol;
const scope_mod = @import("es_parser").scope;
const BindingKind = symbol_mod.BindingKind;
const ScopeId = scope_mod.ScopeId;
const ScopeKind = scope_mod.ScopeKind;
const SymbolId = symbol_mod.SymbolId;

pub const meta = RuleMeta{
    .name = "no-shadow",
    .category = .suspicious,
    .default_severity = .warning,
    .description = "Disallow variable declarations from shadowing variables declared in the outer scope",
};

pub const relevant_tags = [_]Node.Tag{};
pub const needs_semantic = true;

const Messages = enum {
    noShadow,
    noShadowGlobal,
};

/// Whether a declaration also creates a value, not only a type.
fn isValueBinding(kind: BindingKind) bool {
    return switch (kind) {
        .type_decl, .interface_decl, .type_param => false,
        else => true,
    };
}

fn skipKind(kind: BindingKind) bool {
    return kind == .implicit_global;
}

/// One name declared in one scope. ESLint checks it once, whatever the number
/// of declarations.
const Variable = struct {
    first: SymbolId,
    is_value: bool = false,
    /// A declaration belongs to a signature without a body.
    is_signature: bool = false,
    /// A declaration has the `declare` modifier.
    is_declared: bool = false,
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

const Variables = std.HashMapUnmanaged(Key, Variable, KeyContext, std.hash_map.default_max_load_percentage);

/// True when `block` is the body of `declare global { }` or of a `global { }`
/// statement. The parser leaves both as a plain block and drops the keywords,
/// so `global` must be followed by the block and belong to no other code.
fn isGlobalAugmentationBlock(ctx: *const LintContext, block: NodeIndex) bool {
    const brace = ctx.ast.nodeMainToken(block);
    if (brace == 0 or !std.mem.eql(u8, ctx.ast.tokenText(brace - 1), "global")) return false;
    const keyword = brace - 1;
    if (keyword > 0 and std.mem.eql(u8, ctx.ast.tokenText(keyword - 1), "declare")) return true;

    // Without `declare`, the block has to be a statement of its own, not the
    // body of a function or namespace whose header ends in `global`.
    const parent = ctx.parentOf(block);
    if (parent == .none) return false;
    const data = ctx.ast.nodeData(parent);
    const range: ast.SubRange = switch (ctx.ast.nodeTag(parent)) {
        .root, .block_stmt, .static_block => .{ .start = @intFromEnum(data.lhs), .end = @intFromEnum(data.rhs) },
        .switch_case, .switch_default => ctx.ast.extraData(ast.SubRange, @intFromEnum(data.rhs)),
        else => return false,
    };
    // Nor may the statement before it end in `global`, as `return global` does.
    var previous: NodeIndex = .none;
    for (ctx.ast.extra_data[range.start..range.end]) |raw| {
        const statement: NodeIndex = @enumFromInt(raw);
        if (statement == block) break;
        previous = statement;
    }
    return previous == .none or ctx.nodeSpan(previous).end <= ctx.ast.tokenStart(keyword);
}

fn isInGlobalAugmentation(ctx: *const LintContext, node: NodeIndex) bool {
    if (!ctx.isTypeScript()) return false;
    var cur = node;
    while (cur != .none) : (cur = ctx.parentOf(cur)) {
        if (ctx.ast.nodeTag(cur) == .block_stmt and isGlobalAugmentationBlock(ctx, cur)) return true;
    }
    return false;
}

/// `Foo` in `namespace Foo.Bar { }`, which declares no variable in ESLint.
fn isDottedNamespaceName(ctx: *const LintContext, kind: BindingKind, decl: NodeIndex) bool {
    if (kind != .namespace_decl) return false;
    const parent = ctx.parentOf(decl);
    return parent != .none and ctx.ast.nodeTag(parent) == .member_expr;
}

/// A parameter of, or the name of, a function that has no body.
fn isSignatureBinding(ctx: *const LintContext, scopes: anytype, kind: BindingKind, scope: ScopeId, decl: NodeIndex) bool {
    switch (kind) {
        .parameter => {
            const node = scopes.nodeId(scope);
            if (node == .none) return false;
            return switch (ctx.ast.nodeTag(node)) {
                .ts_function_type, .ts_constructor_type, .ts_declare_function,
                .ts_method_signature, .ts_call_signature, .ts_construct_signature,
                => true,
                .method_def, .computed_method_def, .constructor_def,
                .getter_def, .setter_def, .computed_getter_def, .computed_setter_def,
                => ctx.ast.extraData(ast.MethodData, @intFromEnum(ctx.ast.nodeData(node).rhs)).body == .none,
                else => false,
            };
        },
        .function_decl, .function_decl_annex_b => {
            const parent = ctx.parentOf(decl);
            return parent != .none and ctx.ast.nodeTag(parent) == .ts_declare_function;
        },
        else => return false,
    }
}

/// Whether the declaration that binds `decl` is written with `declare`.
fn hasDeclareModifier(ctx: *const LintContext, kind: BindingKind, decl: NodeIndex) bool {
    switch (kind) {
        .@"var", .let, .@"const", .class_decl, .enum_decl, .namespace_decl => {},
        else => return false,
    }
    var cur = decl;
    while (cur != .none) : (cur = ctx.parentOf(cur)) {
        switch (ctx.ast.nodeTag(cur)) {
            .var_decl, .let_decl, .const_decl, .class_decl, .ts_enum_decl, .ts_namespace_decl, .ts_module_decl => break,
            else => {},
        }
    }
    if (cur == .none) return false;
    var token = ctx.ast.nodeMainToken(cur);
    while (true) {
        const text = ctx.ast.tokenText(token);
        if (std.mem.eql(u8, text, "declare")) return true;
        if (token == 0) return false;
        const previous = ctx.ast.tokenText(token - 1);
        if (!std.mem.eql(u8, previous, "declare") and !std.mem.eql(u8, previous, "const") and
            !std.mem.eql(u8, previous, "abstract")) return false;
        token -= 1;
    }
}

/// The span of the declared name. An enum's declaration node is the whole enum.
fn nameSpan(ctx: *const LintContext, decl: NodeIndex) Span {
    if (ctx.ast.nodeTag(decl) != .ts_enum_decl) return ctx.nodeSpan(decl);
    const token = ctx.ast.extraData(ast.EnumData, @intFromEnum(ctx.ast.nodeData(decl).lhs)).name;
    const start = ctx.ast.tokenStart(token);
    return .{ .start = start, .end = start + @as(u32, @intCast(ctx.ast.tokenText(token).len)) };
}

/// `import type x from "m"`, `import type * as x from "m"`, `import { type x }`
/// or `import type x = require("m")`.
fn isTypeImport(ctx: *const LintContext, kind: BindingKind, decl: NodeIndex) bool {
    if (kind == .type_import_binding) return true;
    if (kind != .import_binding) return false;
    const token = ctx.ast.nodeMainToken(decl);
    var before = token;
    if (before >= 2 and std.mem.eql(u8, ctx.ast.tokenText(before - 1), "as") and
        std.mem.eql(u8, ctx.ast.tokenText(before - 2), "*")) before -= 2;
    return before >= 2 and std.mem.eql(u8, ctx.ast.tokenText(before - 1), "type") and
        std.mem.eql(u8, ctx.ast.tokenText(before - 2), "import");
}

/// ESLint `isExternalDeclarationMerging`: `declare module "m"` may redeclare a
/// name imported as a type from "m".
fn isExternalDeclarationMerging(ctx: *const LintContext, outer_kind: BindingKind, outer_decl: NodeIndex, inner_decl: NodeIndex) bool {
    if (!isTypeImport(ctx, outer_kind, outer_decl)) return false;
    var import = outer_decl;
    while (import != .none and ctx.ast.nodeTag(import) != .import_decl) import = ctx.parentOf(import);
    if (import == .none) return false;
    var module = ctx.parentOf(inner_decl);
    while (module != .none) : (module = ctx.parentOf(module)) {
        const tag = ctx.ast.nodeTag(module);
        if (tag == .ts_module_decl or tag == .ts_namespace_decl) break;
    }
    if (module == .none) return false;
    const source = ctx.ast.extraData(ast.ImportData, @intFromEnum(ctx.ast.nodeData(import).lhs)).source;
    const name = ctx.ast.nodeData(module).lhs;
    if (source == .none or name == .none) return false;
    return std.mem.eql(
        u8,
        std.mem.trim(u8, ctx.ast.tokenText(ctx.ast.nodeMainToken(source)), "\"'"),
        std.mem.trim(u8, ctx.ast.tokenText(ctx.ast.nodeMainToken(name)), "\"'"),
    );
}

/// Returns true when `tag` is a function EXPRESSION node (not a declaration).
/// Matches ESLint's FUNC_EXPR_NODE_TYPES = { ArrowFunctionExpression, FunctionExpression }.
fn isFunctionExprTag(tag: Node.Tag) bool {
    return switch (tag) {
        .arrow_fn, .async_arrow_fn,
        .fn_expr, .async_fn_expr,
        .generator_fn_expr, .async_generator_fn_expr,
        => true,
        else => false,
    };
}

/// ESLint `getOuterScope`: skip function-expression-name scopes.
/// In our model we don't have fn-expr-name scopes, so parent = outer.
fn getOuterScope(scopes: anytype, scope_id: ScopeId) ScopeId {
    return scopes.parent(scope_id);
}

/// Find the nearest ancestor CallExpression or NewExpression of `start_node`.
/// Returns .none when no such ancestor exists within sentinel boundaries.
fn findCallAncestor(ctx: *const LintContext, start_node: NodeIndex) NodeIndex {
    var cur = start_node;
    var limit: u32 = 32;
    while (cur != .none and limit > 0) : (limit -= 1) {
        const tag = ctx.ast.nodeTag(cur);
        switch (tag) {
            .call_expr, .optional_call_expr, .new_expr => return cur,
            // Sentinel: stop at function/class/import/catch boundaries.
            .fn_decl, .fn_expr, .async_fn_decl, .async_fn_expr,
            .generator_fn_decl, .generator_fn_expr,
            .async_generator_fn_decl, .async_generator_fn_expr,
            .arrow_fn, .async_arrow_fn,
            .class_decl, .class_expr,
            .import_decl, .catch_clause,
            => return .none,
            else => {},
        }
        cur = ctx.parentOf(cur);
    }
    return .none;
}

/// ESLint `isInitPatternNode`: returns true when the inner binding is inside
/// a function expression that is DIRECTLY passed to a call in the initializer
/// of the outer (shadowed) variable.
///
/// The canonical pattern: `const x = fn((x) => ...)` — param `x` of the arrow
/// is directly inside `fn(...)` which IS the init of `const x`.
///
/// Crucially: if the function expression is nested (e.g. `const x = () => {
/// foo(x => x) }`), `getOuterScope(variableScope) !== outer.scope` and this
/// returns false, so the shadow IS reported.
fn isInitPatternNode(
    ctx: *const LintContext,
    scopes: anytype,
    syms: anytype,
    inner_scope: ScopeId,
    outer: SymbolId,
    outer_scope: ScopeId,
) bool {
    // Step 1: inner variable's nearest var-scope must be a function EXPRESSION scope.
    // For parameters: syms.getScope(inner) IS the function scope.
    // For let/const inside arrow: syms.getScope(inner) is already the arrow scope.
    const var_scope = scopes.nearestVarScope(inner_scope);
    if (!var_scope.isValid()) return false;

    const fn_node = scopes.nodeId(var_scope);
    if (fn_node == .none) return false;

    // Step 2: the scope's block must be a function EXPRESSION (not declaration).
    if (!isFunctionExprTag(ctx.ast.nodeTag(fn_node))) return false;

    // Step 3: getOuterScope(var_scope) must equal the outer variable's scope.
    const fn_outer = getOuterScope(scopes, var_scope);
    if (fn_outer != outer_scope) return false;

    // Step 4: find the nearest CallExpression ancestor of fn_node's parent.
    const fn_parent = ctx.parentOf(fn_node);
    if (fn_parent == .none) return false;
    const call_node = findCallAncestor(ctx, fn_parent);
    if (call_node == .none) return false;
    const call_end = ctx.nodeSpan(call_node).end;

    // Step 5: walk from outer_decl up through VariableDeclarator/AssignmentPattern.
    // If call_end falls within the init/right expression, it IS the init pattern.
    const outer_decl = syms.getDeclNode(outer);
    if (outer_decl == .none) return false;

    var node = ctx.parentOf(outer_decl);
    var limit: u32 = 16;
    while (node != .none and limit > 0) : (limit -= 1) {
        const tag = ctx.ast.nodeTag(node);
        switch (tag) {
            .declarator => {
                const init_node = ctx.ast.nodeData(node).rhs;
                if (init_node != .none) {
                    const isp = ctx.nodeSpan(init_node);
                    if (call_end > isp.start and call_end <= isp.end) return true;
                }
                // Also check for-in/of right expression.
                const var_decl = ctx.parentOf(node);
                if (var_decl != .none) {
                    const for_stmt = ctx.parentOf(var_decl);
                    if (for_stmt != .none) {
                        const ft = ctx.ast.nodeTag(for_stmt);
                        if (ft == .for_in_stmt or ft == .for_of_stmt or ft == .for_await_of_stmt) {
                            const fd = ctx.ast.extraData(ast.ForInOfData, @intFromEnum(ctx.ast.nodeData(for_stmt).lhs));
                            if (fd.expr != .none) {
                                const esp = ctx.nodeSpan(fd.expr);
                                if (call_end > esp.start and call_end <= esp.end) return true;
                            }
                        }
                    }
                }
                return false;
            },
            .assignment_pattern => {
                const rhs = ctx.ast.nodeData(node).rhs;
                if (rhs != .none) {
                    const rsp = ctx.nodeSpan(rhs);
                    if (call_end > rsp.start and call_end <= rsp.end) return true;
                }
                node = ctx.parentOf(node);
                continue;
            },
            // Sentinels: stop walking.
            .fn_decl, .fn_expr, .async_fn_decl, .async_fn_expr,
            .arrow_fn, .async_arrow_fn,
            .class_decl, .class_expr,
            .import_decl, .catch_clause,
            => return false,
            else => {
                node = ctx.parentOf(node);
                continue;
            },
        }
    }
    return false;
}

/// ESLint `isFunctionNameInitializerException`.
fn isFunctionNameInitException(
    ctx: *const LintContext,
    syms: anytype,
    inner: SymbolId,
    inner_kind: BindingKind,
    outer_decl: NodeIndex,
) bool {
    if (inner_kind != .fn_expr_name and inner_kind != .class_expr_name) return false;
    if (outer_decl == .none) return false;

    var outer_container = ctx.parentOf(outer_decl);
    if (outer_container == .none) outer_container = outer_decl;
    var init_node: NodeIndex = .none;
    const outer_tag = ctx.ast.nodeTag(outer_container);
    if (outer_tag == .declarator) {
        init_node = ctx.ast.nodeData(outer_container).rhs;
    } else if (outer_tag == .assignment_pattern) {
        init_node = ctx.ast.nodeData(outer_container).rhs;
    } else {
        const outer_container2 = ctx.parentOf(outer_container);
        if (outer_container2 != .none) {
            const t2 = ctx.ast.nodeTag(outer_container2);
            if (t2 == .declarator) {
                init_node = ctx.ast.nodeData(outer_container2).rhs;
            }
        }
        if (init_node == .none) return false;
    }
    if (init_node == .none) return false;

    const inner_ident = syms.getDeclNode(inner);
    if (inner_ident == .none) return false;
    const fn_or_class = ctx.parentOf(inner_ident);
    if (fn_or_class == .none) return false;

    const init_span = ctx.nodeSpan(init_node);
    const fn_span = ctx.nodeSpan(fn_or_class);
    if (fn_span.start < init_span.start or fn_span.end > init_span.end) return false;

    return unwrapToInit(ctx, fn_or_class) == init_node;
}

fn unwrapToInit(ctx: *const LintContext, start: NodeIndex) NodeIndex {
    var cur = start;
    while (true) {
        const parent = ctx.parentOf(cur);
        if (parent == .none) return cur;
        const ptag = ctx.ast.nodeTag(parent);
        const is_logical = ptag == .logical_and or ptag == .logical_or or ptag == .nullish_coalesce;
        const is_non_test_conditional = (ptag == .conditional) and
            (ctx.ast.nodeData(parent).lhs != cur);
        const is_grouping = ptag == .grouping_expr;
        if (is_logical or is_non_test_conditional or is_grouping) {
            cur = parent;
        } else {
            return cur;
        }
    }
}

fn isFunctionHoisted(kind: BindingKind) bool {
    return kind == .function_decl or kind == .function_decl_annex_b;
}

fn isTypeHoisted(kind: BindingKind) bool {
    return kind == .type_decl or kind == .interface_decl;
}

pub fn runOnSymbols(ctx: *const LintContext) void {
    const syms = ctx.symbols();
    const scopes = ctx.scopes();

    const hoist_str = ctx.getOptionString("hoist") orelse "functions";
    const builtin_globals = ctx.getOptionBool("builtinGlobals", false);
    const ignore_type_value_shadow = ctx.getOptionBool("ignoreTypeValueShadow", true);
    const ignore_fn_type_param = ctx.getOptionBool("ignoreFunctionTypeParameterNameValueShadow", true);
    const ignore_on_init = ctx.getOptionBool("ignoreOnInitialization", false);

    const hoist_all = std.mem.eql(u8, hoist_str, "all");
    const hoist_types_decls = std.mem.eql(u8, hoist_str, "types") or
        std.mem.eql(u8, hoist_str, "functions-and-types");
    const hoist_fn_decls = std.mem.eql(u8, hoist_str, "functions") or
        std.mem.eql(u8, hoist_str, "functions-and-types");

    const sym_count = syms.count();

    // Every declared name by scope. A function expression's name is kept apart:
    // ESLint puts it in a scope of its own, outside the function's scope.
    var variables: Variables = .empty;
    defer variables.deinit(ctx.allocator);
    var expr_names: Variables = .empty;
    defer expr_names.deinit(ctx.allocator);

    var id: u32 = 0;
    while (id < sym_count) : (id += 1) {
        const symbol = SymbolId.fromInt(id);
        const kind = syms.getBindingKind(symbol);
        if (skipKind(kind) or syms.isImplicitGlobal(symbol)) continue;
        const scope = syms.getScope(symbol);
        const decl = syms.getDeclNode(symbol);
        if (!scope.isValid() or decl == .none) continue;
        if (isDottedNamespaceName(ctx, kind, decl) or isInGlobalAugmentation(ctx, decl)) continue;

        const map = if (kind == .fn_expr_name) &expr_names else &variables;
        const entry = map.getOrPut(ctx.allocator, .{ .scope = scope, .name = syms.getName(symbol) }) catch return;
        if (!entry.found_existing) entry.value_ptr.* = .{ .first = symbol };
        const variable = entry.value_ptr;
        if (nameSpan(ctx, decl).start < nameSpan(ctx, syms.getDeclNode(variable.first)).start) variable.first = symbol;
        variable.is_value = variable.is_value or isValueBinding(kind);
        variable.is_signature = variable.is_signature or isSignatureBinding(ctx, scopes, kind, scope, decl);
        variable.is_declared = variable.is_declared or (ctx.language == .dts and hasDeclareModifier(ctx, kind, decl));
    }

    var inner_id: u32 = 0;
    while (inner_id < sym_count) : (inner_id += 1) {
        const inner = SymbolId.fromInt(inner_id);
        const inner_kind = syms.getBindingKind(inner);

        if (skipKind(inner_kind)) continue;
        if (syms.isImplicitGlobal(inner)) continue;

        const inner_scope = syms.getScope(inner);
        if (!inner_scope.isValid()) continue;

        const inner_scope_kind = scopes.kind(inner_scope);
        if ((inner_scope_kind == .global or inner_scope_kind == .module) and !builtin_globals) continue;

        // A class declaration's name is bound again inside the class.
        const inner_scope_node = scopes.nodeId(inner_scope);
        if (inner_kind == .class_decl and inner_scope_node != .none and
            ctx.ast.nodeTag(inner_scope_node) == .class_decl and
            ctx.parentOf(syms.getDeclNode(inner)) == inner_scope_node) continue;

        const inner_name = syms.getName(inner);
        if (inner_name.len == 0) continue;

        if (ctx.optionArrayContains("allow", inner_name)) continue;

        const inner_decl = syms.getDeclNode(inner);
        if (inner_decl == .none) continue;

        const own_map = if (inner_kind == .fn_expr_name) &expr_names else &variables;
        const inner_variable = own_map.get(.{ .scope = inner_scope, .name = inner_name }) orelse continue;
        if (inner_variable.first != inner or inner_variable.is_declared) continue;
        const inner_span = nameSpan(ctx, inner_decl);
        const inner_start = inner_span.start;

        // Walk outwards looking for the same name.
        var found: ?Variable = null;
        var scope_id = inner_scope;
        while (scope_id.isValid()) : (scope_id = scopes.parent(scope_id)) {
            const key = Key{ .scope = scope_id, .name = inner_name };
            if (scope_id != inner_scope) {
                if (variables.get(key)) |variable| {
                    found = variable;
                    break;
                }
            }
            if (expr_names.get(key)) |variable| {
                if (variable.first != inner) {
                    found = variable;
                    break;
                }
            }
        }

        var found_outer: ?SymbolId = if (found) |variable| variable.first else null;
        var outer_is_global = false;

        // A configured or built-in global, which has no declaration.
        if (found_outer == null and builtin_globals and inner_scope_kind != .global) {
            var j: u32 = 0;
            while (j < sym_count) : (j += 1) {
                const candidate = SymbolId.fromInt(j);
                if (!syms.isImplicitGlobal(candidate)) continue;
                if (std.mem.eql(u8, syms.getName(candidate), inner_name)) {
                    found_outer = candidate;
                    outer_is_global = true;
                    break;
                }
            }
        }

        const outer = found_outer orelse continue;
        const outer_kind = syms.getBindingKind(outer);
        const outer_decl = syms.getDeclNode(outer);
        if (outer_decl == .none and !outer_is_global) continue;

        // isFunctionNameInitializerException
        if (isFunctionNameInitException(ctx, syms, inner, inner_kind, outer_decl)) continue;

        // ignoreTypeValueShadow
        if (ignore_type_value_shadow) {
            const outer_is_value = if (found) |variable| !isTypeImport(ctx, outer_kind, outer_decl) and variable.is_value else true;
            if (inner_variable.is_value != outer_is_value) continue;
        }

        // ignoreFunctionTypeParameterNameValueShadow
        if (ignore_fn_type_param and inner_variable.is_signature) continue;

        if (isExternalDeclarationMerging(ctx, outer_kind, outer_decl, inner_decl)) continue;

        // hoist / isInTdz. An overload signature is not a function declaration.
        if (!hoist_all and !outer_is_global) {
            if (inner_start < nameSpan(ctx, outer_decl).start) {
                const outer_hoisted = (hoist_fn_decls and isFunctionHoisted(outer_kind) and
                    !isSignatureBinding(ctx, scopes, outer_kind, syms.getScope(outer), outer_decl)) or
                    (hoist_types_decls and isTypeHoisted(outer_kind));
                if (!outer_hoisted) continue;
            }
        }

        // ignoreOnInitialization (ESLint's isInitPatternNode)
        if (ignore_on_init) {
            const outer_scope = syms.getScope(outer);
            if (isInitPatternNode(ctx, scopes, syms, inner_scope, outer, outer_scope)) continue;
        }

        // Report.
        if (outer_is_global) {
            ctx.reportSpanWithMessageIdAndData(inner_span, "noShadowGlobal", &.{.{ .key = "name", .val = inner_name }});
        } else {
            const start = nameSpan(ctx, outer_decl).start;
            var local = ColumnIndex.init(ctx.allocator, ctx.ast.source, &.{});
            defer local.deinit();
            const position = (ctx.positions orelse &local).locate(start);
            const line_text = std.fmt.allocPrint(ctx.allocator, "{d}", .{position.line + 1}) catch return;
            defer ctx.allocator.free(line_text);
            const column_text = std.fmt.allocPrint(ctx.allocator, "{d}", .{position.column + 1}) catch return;
            defer ctx.allocator.free(column_text);
            ctx.reportSpanWithMessageIdAndData(inner_span, "noShadow", &.{
                .{ .key = "name", .val = inner_name },
                .{ .key = "shadowedLine", .val = line_text },
                .{ .key = "shadowedColumn", .val = column_text },
            });
        }
    }
}

pub fn run(_: NodeIndex, _: *const LintContext) void {}
