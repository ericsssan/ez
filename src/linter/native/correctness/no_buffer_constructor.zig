// GENERATED — do not edit. Source: tools/rule-ir-extract.js + tools/rule-codegen.js.
// Rule: no-buffer-constructor
// Source rule: tests/conformance/eslint/lib/rules/no-buffer-constructor.js

const std = @import("std");
const ast = @import("es_parser").ast;
const NodeIndex = ast.NodeIndex;
const Node = ast.Node;
const LintContext = @import("../../lint_context.zig").LintContext;
const RuleMeta = @import("../rule.zig").RuleMeta;

pub const meta = RuleMeta{
    .name = "no-buffer-constructor",
    .category = .correctness,
    .default_severity = .warning,
    .description = "Disallow use of the `Buffer()` constructor",
};

pub const relevant_tags = [_]Node.Tag{.call_expr, .optional_call_expr, .new_expr};

// messageIds (declared in rule meta.messages — carried for future use)
const Messages = enum {
    deprecated,
};

pub fn run(node: NodeIndex, ctx: *const LintContext) void {
    switch (ctx.nodeTag(node)) {
        .call_expr, .optional_call_expr => {
            if ((std.mem.eql(u8, ctx.tokenText(ctx.nodeMainToken(ctx.nodeData(node).lhs)), "Buffer"))) {
                ctx.reportWithMessageIdAndData(node, "deprecated", &[_]@import("../../lint_context.zig").MessageDataEntry{ .{ .key = "expr", .val = (if (blk: { const __t = ctx.nodeTag(node); break :blk (__t == .call_expr or __t == .optional_call_expr); }) "Buffer()" else "new Buffer()") } });
            }
        },
        .new_expr => {
            if ((std.mem.eql(u8, ctx.tokenText(ctx.nodeMainToken(ctx.nodeData(node).lhs)), "Buffer"))) {
                ctx.reportWithMessageIdAndData(node, "deprecated", &[_]@import("../../lint_context.zig").MessageDataEntry{ .{ .key = "expr", .val = (if (blk: { const __t = ctx.nodeTag(node); break :blk (__t == .call_expr or __t == .optional_call_expr); }) "Buffer()" else "new Buffer()") } });
            }
        },
        else => {},
    }
}
