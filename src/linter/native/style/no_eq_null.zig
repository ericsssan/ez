// The ESLint rule computes the strict operator for its message and suggestions.
const ast = @import("es_parser").ast;
const NodeIndex = ast.NodeIndex;
const Node = ast.Node;
const LintContext = @import("../../lint_context.zig").LintContext;
const RuleMeta = @import("../rule.zig").RuleMeta;

pub const meta = RuleMeta{
    .name = "no-eq-null",
    .category = .style,
    .default_severity = .warning,
    .description = "Disallow `null` comparisons without type-checking operators",
};

pub const relevant_tags = [_]Node.Tag{ .equal, .not_equal };

pub fn run(node: NodeIndex, ctx: *const LintContext) void {
    const operands = ctx.nodeData(node);
    if (ctx.nodeTag(operands.lhs) != .null_literal and ctx.nodeTag(operands.rhs) != .null_literal) return;

    const expected: []const u8 = if (ctx.nodeTag(node) == .equal) "===" else "!==";
    ctx.reportWithMessageIdAndData(node, "unexpected", &.{.{ .key = "expectedOperator", .val = expected }});
}
