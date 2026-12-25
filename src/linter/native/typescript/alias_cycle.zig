// Cycle check for rules that follow type names through the syntax tree.
//
// TypeScript resolves an alias that depends on itself to `any`, so a rule that
// expands aliases must ask before following one, and answer as it would for
// `any`.  Recursion through an object, function, array or tuple type is not a
// cycle: the walk stops there, as the rules' own walks do.

const std = @import("std");
const parser = @import("es_parser");
const ast = parser.ast;
const NodeIndex = ast.NodeIndex;
const LintContext = @import("../../lint_context.zig").LintContext;

/// True when following `name` leads back to a name already being followed.
/// Names are matched as the rules match them: every alias and every type
/// parameter constraint spelled that way.
pub fn dependsOnItself(name: []const u8, ctx: *const LintContext) bool {
    var walk: Walk = .{ .ctx = ctx };
    return walk.follow(name, null, false);
}

/// Names already being followed, kept on the caller's stack.  Walks over
/// `extends` clauses use it too.
pub const Path = struct {
    name: []const u8,
    outer: ?*const Path,

    pub fn has(path: ?*const Path, name: []const u8) bool {
        var open = path;
        while (open) |p| : (open = p.outer) {
            if (std.mem.eql(u8, p.name, name)) return true;
        }
        return false;
    }
};

/// Bounds the work on heavily shared alias graphs.  Past it the name is not
/// followed.
const max_steps = 512;

const Walk = struct {
    ctx: *const LintContext,
    steps: u32 = 0,

    /// `element` is set under an indexed access, which reaches into the
    /// array or tuple the name stands for.
    fn follow(self: *Walk, name: []const u8, path: ?*const Path, element: bool) bool {
        if (Path.has(path, name)) return true;
        const here: Path = .{ .name = name, .outer = path };
        const ctx = self.ctx;
        const total: u32 = @intCast(ctx.ast.nodes.len);
        var i: u32 = 0;
        while (i < total) : (i += 1) {
            const ni: NodeIndex = @fromBackingInt(@intCast(i));
            const body = switch (ctx.nodeTag(ni)) {
                .ts_type_alias_decl => blk: {
                    const data = ctx.nodeData(ni).lhs;
                    if (data == .none) continue;
                    const alias = ctx.extraData(ast.TypeAliasData, @backingInt(data));
                    if (!std.mem.eql(u8, ctx.tokenText(alias.name), name)) continue;
                    break :blk alias.type_node;
                },
                .ts_type_parameter => blk: {
                    if (!std.mem.eql(u8, ctx.tokenText(ctx.nodeMainToken(ni)), name)) continue;
                    break :blk ctx.nodeData(ni).lhs;
                },
                else => continue,
            };
            if (self.visit(body, &here, element)) return true;
        }
        return false;
    }

    fn visit(self: *Walk, node: NodeIndex, path: *const Path, element: bool) bool {
        if (node == .none) return false;
        self.steps += 1;
        if (self.steps > max_steps) return true;
        const ctx = self.ctx;
        const data = ctx.nodeData(node);
        return switch (ctx.nodeTag(node)) {
            .ts_parenthesized_type => self.visit(data.lhs, path, element),
            .ts_union_type, .ts_intersection_type => self.visitRange(data, path, element),
            .ts_type_reference => self.follow(ctx.tokenText(ctx.nodeMainToken(node)), path, element),
            .ts_indexed_access_type => self.visit(data.lhs, path, true) or self.visit(data.rhs, path, false),
            .ts_array_type => element and self.visit(data.lhs, path, false),
            .ts_tuple_type => element and self.visitRange(data, path, false),
            else => false,
        };
    }

    fn visitRange(self: *Walk, data: ast.Node.Data, path: *const Path, element: bool) bool {
        const start = @backingInt(data.lhs);
        const end = @backingInt(data.rhs);
        if (start > end or end > self.ctx.ast.extra_data.len) return false;
        for (self.ctx.ast.extra_data[start..end]) |raw| {
            if (self.visit(@fromBackingInt(@intCast(raw)), path, element)) return true;
        }
        return false;
    }
};
