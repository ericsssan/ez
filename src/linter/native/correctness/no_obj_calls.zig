// Rule: no-obj-calls

const std = @import("std");
const ast = @import("es_parser").ast;
const NodeIndex = ast.NodeIndex;
const Node = ast.Node;
const LintContext = @import("../../lint_context.zig").LintContext;
const RuleMeta = @import("../rule.zig").RuleMeta;
const ref_mod = @import("es_parser").reference;
const ReferenceId = ref_mod.ReferenceId;

pub const meta = RuleMeta{
    .name = "no-obj-calls",
    .category = .correctness,
    .default_severity = .warning,
    .description = "Disallow calling global object properties as functions",
};

pub const relevant_tags = [_]Node.Tag{ .call_expr, .optional_call_expr, .new_expr };

pub const needs_semantic = true;

const allNonCallableGlobals = [_][]const u8{ "Math", "JSON", "Reflect", "Atomics", "Intl" };

const globalObjectNames = [_][]const u8{ "globalThis", "window", "self", "global" };

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |candidate| if (std.mem.eql(u8, candidate, name)) return true;
    return false;
}

fn isDefinedNonCallableGlobal(name: []const u8, ctx: *const LintContext) bool {
    if (!containsName(&allNonCallableGlobals, name)) return false;
    if (!ctx.isTypeScript()) return ctx.isDefinedGlobal(name);

    // Preserve the TypeScript rule's existing edition and override behavior.
    if (ctx.globalIsOff(name)) return false;
    const since: u16 = if (std.mem.eql(u8, name, "Atomics"))
        2017
    else if (containsName(&.{ "Reflect", "Intl" }, name))
        2015
    else
        return true;
    return ctx.getEcmaVersion() >= since or ctx.globalIsExplicitlyEnabled(name);
}

/// A property on a defined global object is independent of a same-named
/// identifier binding. For example, disabling `JSON` leaves `globalThis.JSON`.
fn nonCallableGlobalPropertyName(member: NodeIndex, ctx: *const LintContext) ?[]const u8 {
    const obj = ctx.nodeData(member).lhs;
    if (obj == .none or ctx.nodeTag(obj) != .identifier) return null;
    const object_name = ctx.tokenText(ctx.nodeMainToken(obj));
    if (!containsName(&globalObjectNames, object_name)) return null;
    const name = ctx.tokenText(ctx.nodeMainToken(member));
    if (ctx.isTypeScript()) {
        const is_global_object = if (std.mem.eql(u8, object_name, "globalThis"))
            ctx.isKnownImplicitGlobal(obj)
        else
            !ctx.identifierShadowsBindingOrGlobal(obj);
        return if (is_global_object and isDefinedNonCallableGlobal(name, ctx)) name else null;
    }
    if (!ctx.isKnownImplicitGlobal(obj)) return null;
    return if (containsName(&allNonCallableGlobals, name)) name else null;
}

/// Check if an expression is a non-callable global reference:
/// - Direct identifier: `JSON`, `Math`, etc.
/// - Member: `globalThis.JSON`, `window.Atomics`, etc.
/// - Ternary: either branch matches (may-analysis)
fn exprIsNonCallableGlobal(expr: NodeIndex, ctx: *const LintContext) bool {
    if (expr == .none) return false;
    var n = expr;
    while (ctx.nodeTag(n) == .grouping_expr) n = ctx.nodeData(n).lhs;
    switch (ctx.nodeTag(n)) {
        .identifier => {
            const name = ctx.tokenText(ctx.nodeMainToken(n));
            if (!isDefinedNonCallableGlobal(name, ctx)) return false;
            return ctx.isGlobalReference(n) or (ctx.isTypeScript() and ctx.nodeRefId(n) == .none);
        },
        .member_expr, .optional_member_expr => return nonCallableGlobalPropertyName(n, ctx) != null,
        .conditional => {
            const idx = @intFromEnum(ctx.nodeData(n).rhs);
            if (idx + 1 >= ctx.ast.extra_data.len) return false;
            const cond = ctx.extraData(ast.Conditional, idx);
            return exprIsNonCallableGlobal(cond.consequent, ctx) or
                exprIsNonCallableGlobal(cond.alternate, ctx);
        },
        else => return false,
    }
}

pub fn run(node: NodeIndex, ctx: *const LintContext) void {
    const callee = ctx.nodeSkipGrouping(ctx.nodeData(node).lhs);
    if (callee == .none) return;
    const tag = ctx.nodeTag(callee);
    if (tag != .member_expr and tag != .optional_member_expr) return;
    if (nonCallableGlobalPropertyName(callee, ctx)) |name| {
        ctx.reportWithMessageIdAndData(node, "unexpectedCall", &.{.{ .key = "name", .val = name }});
    }
}

pub fn runOnSymbols(ctx: *const LintContext) void {
    const refs = ctx.references();
    const count = refs.count();
    var r: u32 = 0;
    while (r < count) : (r += 1) {
        const ref_id = ReferenceId.fromInt(r);
        const ref_identifier = refs.getNode(ref_id);
        const name = ctx.tokenText(ctx.nodeMainToken(ref_identifier));

        // Case 1: direct call of an implicit global (Math(), JSON(), etc.)
        if (refs.isResolved(ref_id)) {
            const sym = refs.getSymbol(ref_id);
            if (sym == .none or !ctx.symbols().isImplicitGlobal(sym)) {
                // Resolved to a local — check for unexpectedRefCall (variable aliasing)
                if (sym != .none) {
                    const parent = ctx.parentOfSkipGrouping(ref_identifier);
                    const pt = ctx.nodeTag(parent);
                    const is_call = (pt == .call_expr or pt == .optional_call_expr or pt == .new_expr) and
                        ctx.calleeOf(parent) == ref_identifier;
                    if (is_call) {
                        if (ctx.declaredInitializerOf(ref_identifier)) |init| {
                            if (exprIsNonCallableGlobal(init, ctx)) {
                                ctx.reportWithMessageId(parent, "unexpectedRefCall");
                            }
                        }
                    }
                }
                continue;
            }
        }

        if (!isDefinedNonCallableGlobal(name, ctx)) continue;
        const parent = ctx.parentOfSkipGrouping(ref_identifier);
        const pt = ctx.nodeTag(parent);
        const is_call = (pt == .call_expr or pt == .optional_call_expr or pt == .new_expr) and
            ctx.calleeOf(parent) == ref_identifier;
        if (is_call) {
            ctx.reportWithMessageIdAndData(parent, "unexpectedCall", &.{.{ .key = "name", .val = name }});
        }
    }
}
