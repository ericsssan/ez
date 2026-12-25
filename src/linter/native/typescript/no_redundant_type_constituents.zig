// HAND-WRITTEN — type-aware rule.
// Rule: @typescript-eslint/no-redundant-type-constituents
//
// Reports members of unions and intersections that do nothing or
// override their peers.  See messageIds below for the relationships.

const std = @import("std");
const parser = @import("es_parser");
const ast = parser.ast;
const NodeIndex = ast.NodeIndex;
const Node = ast.Node;
const LintContext = @import("../../lint_context.zig").LintContext;
const RuleMeta = @import("../rule.zig").RuleMeta;
const type_names = @import("../../type_names.zig");

pub const meta = RuleMeta{
    .name = "no-redundant-type-constituents",
    .category = .style,
    .default_severity = .@"error",
    .description = "Disallow members of unions and intersections that do nothing or override others",
    .lang = .ts_only,
};

pub const needs_semantic = true;

pub const relevant_tags = [_]Node.Tag{ .ts_union_type, .ts_intersection_type };

const Primitive = enum { number, string, boolean, bigint };

/// The upstream type flags the rule distinguishes.
const Flag = enum {
    any,
    never,
    unknown,
    primitive,
    literal,
    /// `boolean` reached through an alias.  It is the union `false | true`,
    /// so it overrides literals in a union but is not the `boolean` keyword
    /// in an intersection.
    boolean_union,
    other,
    /// A name with no declaration the file can follow.  Only meaningful for a
    /// direct constituent; inside an alias body it is treated as `other`.
    unresolved,
};

/// One constituent of the type a node resolves to.
const Part = struct {
    flag: Flag,
    primitive: Primitive = .string,
    /// Source spelling of a literal; null is a template literal type.
    spelling: ?[]const u8 = null,
};

pub fn run(node: NodeIndex, ctx: *const LintContext) void {
    const tag = ctx.nodeTag(node);
    // Skip nested unions/intersections that are inside another union/intersection
    // of the SAME kind — TSe processes only the outermost.
    const parent = ctx.parentOf(node);
    if (parent != .none) {
        var p = parent;
        while (ctx.nodeTag(p) == .ts_parenthesized_type) p = ctx.parentOf(p);
        if (ctx.nodeTag(p) == tag) return;
    }
    // Skip when inside a function return type — `string | never` etc.
    // are intentional there per TSe's checker behavior.
    if (isInReturnTypePosition(node, ctx)) return;
    const raw_members = rangeOf(node, ctx);
    if (raw_members.len < 2) return;

    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    var eval: Evaluator = .{ .ctx = ctx, .arena = arena.allocator() };

    var members: std.ArrayList(Member) = .empty;
    for (raw_members) |raw| {
        // Report on the inner expression rather than the surrounding parens.
        const n = unparenthesized(@enumFromInt(raw), ctx);
        const parts = eval.nodeParts(n) catch return;
        members.append(eval.arena, .{ .node = n, .parts = parts }) catch return;
    }

    if (tag == .ts_union_type) {
        reportUnion(members.items, eval.arena, ctx);
    } else {
        reportIntersection(members.items, ctx);
    }
}

const Member = struct {
    node: NodeIndex,
    parts: []const Part,
};

fn rangeOf(node: NodeIndex, ctx: *const LintContext) []const u32 {
    const data = ctx.nodeData(node);
    const s = @intFromEnum(data.lhs);
    const e = @intFromEnum(data.rhs);
    if (s >= e or e > ctx.ast.extra_data.len) return &.{};
    return ctx.ast.extra_data[s..e];
}

/// Compute the span for a ts_union_type / ts_intersection_type node
/// EXCLUDING any trailing punctuation (the parser sets main_token to
/// the token AFTER the last member, so nodeSpan includes the
/// surrounding `)` or other delimiter).  Returns span covering
/// first-member-start..last-member-end.
fn unionSpan(node: NodeIndex, ctx: *const LintContext) parser.span.Span {
    const tag = ctx.nodeTag(node);
    if (tag != .ts_union_type and tag != .ts_intersection_type) {
        return ctx.nodeSpan(node);
    }
    const data = ctx.nodeData(node);
    const s = @intFromEnum(data.lhs);
    const e = @intFromEnum(data.rhs);
    if (s >= e or e > ctx.ast.extra_data.len) return ctx.nodeSpan(node);
    const first_raw = ctx.ast.extra_data[s];
    const last_raw = ctx.ast.extra_data[e - 1];
    const first_n: NodeIndex = @enumFromInt(first_raw);
    const last_n: NodeIndex = @enumFromInt(last_raw);
    const fs = ctx.nodeSpan(first_n);
    const ls = ctx.nodeSpan(last_n);
    return .{ .start = fs.start, .end = ls.end };
}

fn memberSpan(node: NodeIndex, ctx: *const LintContext) parser.span.Span {
    var sp = unionSpan(node, ctx);
    // Negative literal type `-1n` / `-1`: parser creates a ts_type_reference
    // with main_token = `-`; nodeSpan only covers `-`.  Extend through
    // the immediately-following numeric literal so the diag span
    // matches what TS reports.
    if (ctx.nodeTag(node) == .ts_type_reference) {
        const main_tok = ctx.nodeMainToken(node);
        if (ctx.ast.tokenTag(main_tok) == .minus and main_tok + 1 < ctx.ast.tokens.len) {
            const nt = ctx.ast.tokenTag(main_tok + 1);
            if (nt == .number_literal or nt == .bigint_literal) {
                const next_start = ctx.ast.tokenStart(main_tok + 1);
                const next_len = ctx.ast.tokens.items(.len)[main_tok + 1];
                sp.end = next_start + next_len;
            }
        }
    }
    return sp;
}

fn reportNode(node: NodeIndex, msgid: []const u8, ctx: *const LintContext) void {
    ctx.reportSpanWithMessageId(memberSpan(node, ctx), msgid);
}

fn unparenthesized(node: NodeIndex, ctx: *const LintContext) NodeIndex {
    var current = node;
    while (current != .none and ctx.nodeTag(current) == .ts_parenthesized_type) {
        current = ctx.nodeData(current).lhs;
    }
    return current;
}

fn directLiteral(node: NodeIndex, arena: std.mem.Allocator, ctx: *const LintContext) ?Part {
    var tok = ctx.nodeMainToken(node);
    const negative = ctx.ast.tokenTag(tok) == .minus;
    if (negative) {
        tok += 1;
        if (tok >= ctx.ast.tokens.len) return null;
    }
    const primitive: Primitive = switch (ctx.ast.tokenTag(tok)) {
        .number_literal => .number,
        .bigint_literal => .bigint,
        .string_literal => .string,
        .kw_true, .kw_false => .boolean,
        else => return null,
    };
    const token = ctx.tokenText(tok);
    return .{
        .flag = .literal,
        .primitive = primitive,
        .spelling = if (negative) std.fmt.allocPrint(arena, "-{s}", .{token}) catch return null else token,
    };
}

fn templateLiteral(node: NodeIndex, ctx: *const LintContext) ?Part {
    const head = ctx.nodeMainToken(node);
    const prefix = ctx.tokenText(head);
    if (ctx.ast.tokenTag(head) == .template_no_sub) {
        return .{ .flag = .literal, .primitive = .string, .spelling = prefix };
    }
    // Limit interpolation to a single known open primitive. The checker
    // cannot reliably distinguish all finite, opaque and unresolved templates.
    const data = ctx.nodeData(node);
    const start = @intFromEnum(data.lhs);
    const end = @intFromEnum(data.rhs);
    if (end > ctx.ast.extra_data.len or end < start or end - start != 3) return null;
    const middle = unparenthesized(@enumFromInt(ctx.ast.extra_data[start + 1]), ctx);
    if (middle == .none or ctx.nodeTag(middle) != .ts_type_reference) return null;
    const tok = ctx.nodeMainToken(middle);
    if (ctx.nodeSpan(middle).end != ctx.tokenEnd(tok)) return null;
    const primitive = std.meta.stringToEnum(Primitive, ctx.tokenText(tok)) orelse return null;
    if (primitive == .boolean) return null;
    if (primitive == .string) {
        const tail: NodeIndex = @enumFromInt(ctx.ast.extra_data[start + 2]);
        const suffix = ctx.tokenText(ctx.nodeMainToken(tail));
        // An unadorned `${string}` is just string. An escape may also be
        // a line continuation, so only count a guaranteed nonempty quasi.
        const has_prefix = prefix.len > 3 and std.mem.indexOfScalar(u8, prefix, '\\') == null;
        const has_suffix = suffix.len > 2 and std.mem.indexOfScalar(u8, suffix, '\\') == null;
        if (!has_prefix and !has_suffix) return null;
    }
    return .{ .flag = .literal, .primitive = .string, .spelling = null };
}

/// An alias whose body is being classified.
const Frame = struct {
    decl: NodeIndex,
    parent: ?*Frame,
    depth: u32,
    /// Set when the alias turns out to depend on itself.
    circular: bool = false,
};

/// Where a type node is being read from.
const Scope = struct {
    frame: ?*Frame = null,
    /// Type parameters of the alias being expanded, the arguments given for
    /// them, and the scope those arguments were written in.
    params: []const u32 = &.{},
    args: []const u32 = &.{},
    caller: ?*const Scope = null,
};

/// Bounds on expansion of generic aliases, which are not cached.  Cycles end
/// through the frame stack, not through these.
const max_depth = 128;
const max_steps = 4096;
const max_combinations = 64;

const any_part = [_]Part{.{ .flag = .any }};
const never_part = [_]Part{.{ .flag = .never }};
const other_part = [_]Part{.{ .flag = .other }};

const EvalError = std.mem.Allocator.Error;

/// Resolves type nodes to the constituents upstream's checker would report:
/// aliases are followed, unions flattened and reduced, and an alias that
/// depends on itself is `any`.
const Evaluator = struct {
    ctx: *const LintContext,
    arena: std.mem.Allocator,
    cache: std.AutoHashMapUnmanaged(NodeIndex, []const Part) = .empty,
    steps: u32 = 0,

    /// Constituents of a direct member of a union or intersection.
    fn nodeParts(self: *Evaluator, node: NodeIndex) EvalError![]const Part {
        const n = unparenthesized(node, self.ctx);
        if (n == .none) return &other_part;
        if (self.ctx.nodeTag(n) == .ts_union_type) {
            var all: std.ArrayList(Part) = .empty;
            for (rangeOf(n, self.ctx)) |raw| {
                try all.appendSlice(self.arena, try self.nodeParts(@enumFromInt(raw)));
            }
            return all.items;
        }
        self.steps = 0;
        const parts = try self.typeOf(n, &.{});
        const is_keyword = self.ctx.nodeTag(n) == .ts_type_reference and
            std.mem.eql(u8, self.ctx.tokenText(self.ctx.nodeMainToken(n)), "boolean");
        if (!is_keyword and isBoolean(parts)) {
            return try self.single(.{ .flag = .boolean_union, .primitive = .boolean });
        }
        return parts;
    }

    fn single(self: *Evaluator, part: Part) EvalError![]const Part {
        return try self.arena.dupe(Part, &.{part});
    }

    fn typeOf(self: *Evaluator, node: NodeIndex, scope: *const Scope) EvalError![]const Part {
        const ctx = self.ctx;
        const n = unparenthesized(node, ctx);
        if (n == .none) return &other_part;
        self.steps += 1;
        if (self.steps > max_steps) return &other_part;
        switch (ctx.nodeTag(n)) {
            .ts_union_type => {
                var all: std.ArrayList(Part) = .empty;
                for (rangeOf(n, ctx)) |raw| {
                    try all.appendSlice(self.arena, try self.typeOf(@enumFromInt(raw), scope));
                }
                return self.unite(all.items);
            },
            .ts_intersection_type => return self.intersect(rangeOf(n, ctx), scope),
            .ts_type_reference => return self.reference(n, scope),
            .string_literal, .number_literal, .bigint_literal, .boolean_literal, .unary_minus => {
                return if (directLiteral(n, self.arena, ctx)) |part| self.single(part) else &other_part;
            },
            .template_literal, .ts_template_literal_type => {
                return if (templateLiteral(n, ctx)) |part| self.single(part) else &other_part;
            },
            .ts_keyof_type => {
                // `keyof X` depends on X; `readonly X[]` shares the node tag.
                if (ctx.ast.tokenTag(ctx.nodeMainToken(n)) == .kw_keyof) {
                    _ = try self.typeOf(ctx.nodeData(n).lhs, scope);
                }
                return &other_part;
            },
            .ts_indexed_access_type => {
                _ = try self.typeOf(ctx.nodeData(n).lhs, scope);
                _ = try self.typeOf(ctx.nodeData(n).rhs, scope);
                return &other_part;
            },
            else => return &other_part,
        }
    }

    fn reference(self: *Evaluator, node: NodeIndex, scope: *const Scope) EvalError![]const Part {
        const ctx = self.ctx;
        const data = ctx.nodeData(node);
        const main_tok = ctx.nodeMainToken(node);
        switch (ctx.ast.tokenTag(main_tok)) {
            .number_literal, .bigint_literal, .string_literal, .kw_true, .kw_false, .minus => {
                return if (directLiteral(node, self.arena, ctx)) |part| self.single(part) else &other_part;
            },
            .kw_null, .kw_void, .kw_this => return &other_part,
            else => {},
        }
        const name = ctx.tokenText(main_tok);
        if (std.mem.eql(u8, name, "any")) return &any_part;
        if (std.mem.eql(u8, name, "never")) return &never_part;
        if (std.mem.eql(u8, name, "unknown")) return self.single(.{ .flag = .unknown });
        if (std.meta.stringToEnum(Primitive, name)) |primitive| {
            return self.single(.{ .flag = .primitive, .primitive = primitive });
        }
        if (std.mem.eql(u8, name, "undefined") or std.mem.eql(u8, name, "symbol") or
            std.mem.eql(u8, name, "object")) return &other_part;

        for (scope.params, 0..) |raw, i| {
            const param: NodeIndex = @enumFromInt(raw);
            if (!std.mem.eql(u8, ctx.tokenText(ctx.nodeMainToken(param)), name)) continue;
            if (i < scope.args.len) return self.typeOf(@enumFromInt(scope.args[i]), scope.caller.?);
            // A default sees only the parameters before its own.
            var earlier = scope.*;
            earlier.params = scope.params[0..i];
            return self.typeOf(ctx.nodeData(param).rhs, &earlier);
        }

        // A qualified name is a `member_expr`; its root says whether the file
        // declares anything by that name.
        var root = data.lhs;
        while (root != .none and ctx.nodeTag(root) == .member_expr) root = ctx.nodeData(root).lhs;
        const binding = ctx.declOf(root);
        const imported = if (binding) |b| isImported(b, ctx) else false;
        // Finds what `declOf` cannot: a type exported by another block of a
        // merged namespace.
        if (!imported and root == data.lhs) {
            const decls = type_names.find(node, name, ctx);
            for (decls) |decl| {
                if (ctx.nodeTag(decl) == .ts_type_alias_decl) return self.alias(decl, data.rhs, scope);
            }
            if (decls.len != 0) return &other_part;
        }
        if (binding != null and !imported) return &other_part;
        if (std.mem.eql(u8, name, "Date") or std.mem.eql(u8, name, "Promise") or
            std.mem.eql(u8, name, "Array") or std.mem.eql(u8, name, "ReadonlyArray")) return &other_part;
        return self.single(.{ .flag = .unresolved });
    }

    fn alias(self: *Evaluator, decl: NodeIndex, type_args: NodeIndex, scope: *const Scope) EvalError![]const Part {
        const ctx = self.ctx;
        var open = scope.frame;
        while (open) |frame| : (open = frame.parent) {
            if (frame.decl != decl) continue;
            // Every alias from here back to the repeated one is in the cycle.
            var member = scope.frame;
            while (member) |m| : (member = m.parent) {
                m.circular = true;
                if (m == frame) break;
            }
            return &any_part;
        }

        const data = aliasData(decl, ctx);
        const generic = data.type_params != data.type_params_end;
        if (!generic) {
            if (self.cache.get(decl)) |parts| return parts;
        }
        const depth = if (scope.frame) |f| f.depth + 1 else 0;
        if (depth >= max_depth) return &other_part;

        var frame: Frame = .{ .decl = decl, .parent = scope.frame, .depth = depth };
        var inner: Scope = .{ .frame = &frame, .caller = scope };
        if (generic and data.type_params_end <= ctx.ast.extra_data.len) {
            inner.params = ctx.ast.extra_data[data.type_params..data.type_params_end];
            if (type_args != .none) {
                const range = ctx.extraData(ast.SubRange, @intFromEnum(type_args));
                if (range.start <= range.end and range.end <= ctx.ast.extra_data.len) {
                    inner.args = ctx.ast.extra_data[range.start..range.end];
                }
            }
        }
        var parts = try self.typeOf(data.type_node, &inner);
        if (frame.circular) {
            parts = &any_part;
        } else if (parts.len == 1 and parts[0].flag == .unresolved) {
            parts = &other_part;
        }
        if (!generic) try self.cache.put(self.arena, decl, parts);
        return parts;
    }

    /// Union reduction: `any` and `unknown` absorb, `never` drops out,
    /// repeated literals collapse, and a primitive absorbs its literals.
    fn unite(self: *Evaluator, parts: []const Part) EvalError![]const Part {
        var primitives: std.EnumSet(Primitive) = .{};
        var has_unknown = false;
        for (parts) |part| switch (part.flag) {
            .any => return &any_part,
            .unknown => has_unknown = true,
            .primitive => primitives.insert(part.primitive),
            else => {},
        };
        if (has_unknown) return self.single(.{ .flag = .unknown });
        // `boolean` is `false | true`.
        const has_boolean = primitives.contains(.boolean);
        primitives.remove(.boolean);

        var out: std.ArrayList(Part) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var seen_primitive: std.EnumSet(Primitive) = .{};
        var seen_other = false;
        if (has_boolean) {
            for ([_][]const u8{ "false", "true" }) |spelling| {
                try self.addLiteral(&out, &seen, .{ .flag = .literal, .primitive = .boolean, .spelling = spelling });
            }
        }
        for (parts) |part| switch (part.flag) {
            .literal => if (!primitives.contains(part.primitive)) try self.addLiteral(&out, &seen, part),
            .boolean_union => for ([_][]const u8{ "false", "true" }) |spelling| {
                try self.addLiteral(&out, &seen, .{ .flag = .literal, .primitive = .boolean, .spelling = spelling });
            },
            .primitive => if (part.primitive != .boolean and !seen_primitive.contains(part.primitive)) {
                seen_primitive.insert(part.primitive);
                try out.append(self.arena, part);
            },
            .other, .unresolved => if (!seen_other) {
                seen_other = true;
                try out.append(self.arena, .{ .flag = .other });
            },
            .never, .any, .unknown => {},
        };
        if (out.items.len == 0) return &never_part;
        return out.items;
    }

    fn addLiteral(self: *Evaluator, out: *std.ArrayList(Part), seen: *std.StringHashMapUnmanaged(void), part: Part) EvalError!void {
        // Quote style does not distinguish string literals.
        const spelling = part.spelling orelse "";
        const value = if (part.primitive == .string and spelling.len >= 2) spelling[1 .. spelling.len - 1] else spelling;
        const key = try std.fmt.allocPrint(self.arena, "{s}{}:{s}", .{ @tagName(part.primitive), part.spelling == null, value });
        const entry = try seen.getOrPut(self.arena, key);
        if (!entry.found_existing) try out.append(self.arena, part);
    }

    /// Intersection reduction, distributing over union members.
    fn intersect(self: *Evaluator, members: []const u32, scope: *const Scope) EvalError![]const Part {
        var combined: []const Part = &.{.{ .flag = .unknown }};
        var has_any = false;
        var has_never = false;
        for (members) |raw| {
            const parts = try self.typeOf(@enumFromInt(raw), scope);
            if (parts.len == 1 and parts[0].flag == .any) has_any = true;
            if (parts.len == 1 and parts[0].flag == .never) has_never = true;
            if (has_any or has_never) continue;
            if (combined.len * parts.len > max_combinations) return &other_part;
            var next: std.ArrayList(Part) = .empty;
            for (combined) |a| for (parts) |b| try next.append(self.arena, meet(a, b));
            combined = try self.unite(next.items);
        }
        if (has_never) return &never_part;
        if (has_any) return &any_part;
        return combined;
    }
};

fn aliasData(decl: NodeIndex, ctx: *const LintContext) ast.TypeAliasData {
    return ctx.extraData(ast.TypeAliasData, @intFromEnum(ctx.nodeData(decl).lhs));
}

/// The intersection of two single types.
fn meet(a: Part, b: Part) Part {
    if (a.flag == .unknown) return b;
    if (b.flag == .unknown) return a;
    if (a.flag == .never or b.flag == .never) return never_part[0];
    const a_known = a.flag == .primitive or a.flag == .literal;
    const b_known = b.flag == .primitive or b.flag == .literal;
    if (!a_known or !b_known) return other_part[0];
    if (a.primitive != b.primitive) return never_part[0];
    if (a.flag == .primitive) return b;
    if (b.flag == .primitive) return a;
    if (a.spelling == null or b.spelling == null) return other_part[0];
    const x = a.spelling.?;
    const y = b.spelling.?;
    const same = if (a.primitive == .string and x.len >= 2 and y.len >= 2)
        std.mem.eql(u8, x[1 .. x.len - 1], y[1 .. y.len - 1])
    else
        std.mem.eql(u8, x, y);
    return if (same) a else never_part[0];
}

/// True for the constituents of `boolean`.
fn isBoolean(parts: []const Part) bool {
    if (parts.len == 1) return parts[0].flag == .primitive and parts[0].primitive == .boolean;
    if (parts.len != 2) return false;
    for (parts) |part| {
        if (part.flag != .literal or part.primitive != .boolean) return false;
    }
    return true;
}

fn isImported(binding: NodeIndex, ctx: *const LintContext) bool {
    var n = binding;
    while (n != .none) : (n = ctx.parentOf(n)) {
        if (ctx.nodeTag(n) == .import_decl) return true;
    }
    return false;
}

fn hasLiteral(members: []const Member) bool {
    for (members) |member| {
        for (member.parts) |part| if (part.flag == .literal) return true;
    }
    return false;
}

/// An unresolved name is only reported next to a literal: the file alone
/// cannot tell a missing name from a global type it does not declare.
fn reportUnresolved(members: []const Member, ctx: *const LintContext) void {
    if (!hasLiteral(members)) return;
    for (members) |member| {
        for (member.parts) |part| {
            if (part.flag == .unresolved) reportNode(member.node, "errorTypeOverrides", ctx);
        }
    }
}

const Literal = struct { member: NodeIndex, part: Part };

fn reportUnion(members: []const Member, arena: std.mem.Allocator, ctx: *const LintContext) void {
    var literals: std.ArrayList(Literal) = .empty;
    var primitives: std.EnumSet(Primitive) = .{};
    for (members) |member| {
        for (member.parts) |part| switch (part.flag) {
            .any, .unknown => reportNode(member.node, "overrides", ctx),
            .never => reportNode(member.node, "overridden", ctx),
            .literal => literals.append(arena, .{ .member = member.node, .part = part }) catch return,
            .primitive, .boolean_union => primitives.insert(part.primitive),
            .other, .unresolved => {},
        };
    }
    reportUnresolved(members, ctx);
    reportLiteralOverrides(literals.items, primitives, arena, ctx);
}

fn reportLiteralOverrides(literals: []const Literal, primitives: std.EnumSet(Primitive), arena: std.mem.Allocator, ctx: *const LintContext) void {
    var order: [4]Primitive = undefined;
    var order_len: usize = 0;
    var seen: std.EnumSet(Primitive) = .{};
    for (literals) |entry| {
        const primitive = entry.part.primitive;
        if (!primitives.contains(primitive) or seen.contains(primitive)) continue;
        seen.insert(primitive);
        order[order_len] = primitive;
        order_len += 1;
    }

    var values: std.ArrayList(?[]const u8) = .empty;
    var start: usize = 0;
    while (start < literals.len) {
        const member = literals[start].member;
        var end = start + 1;
        while (end < literals.len and literals[end].member == member) : (end += 1) {}
        for (order[0..order_len]) |primitive| {
            values.clearRetainingCapacity();
            for (literals[start..end]) |entry| {
                if (entry.part.primitive == primitive) values.append(arena, entry.part.spelling) catch return;
            }
            if (values.items.len == 0) continue;
            const spellings = std.json.Stringify.valueAlloc(arena, values.items, .{}) catch return;
            // Keep the report if its spellings cannot fit the wire's u16
            // data length. Use the already formatted `literal` field.
            const fits_wire = spellings.len <= std.math.maxInt(u16);
            ctx.reportSpanWithMessageIdAndData(memberSpan(member, ctx), "literalOverridden", &.{
                if (fits_wire)
                    .{ .key = "literalSpellings", .val = spellings }
                else
                    .{ .key = "literal", .val = "This literal group" },
                .{ .key = "primitive", .val = @tagName(primitive) },
            });
        }
        start = end;
    }
}

fn reportIntersection(members: []const Member, ctx: *const LintContext) void {
    var literals: std.EnumSet(Primitive) = .{};
    var primitives: std.EnumSet(Primitive) = .{};
    var has_union = false;
    for (members) |member| {
        if (member.parts.len >= 2) has_union = true;
        for (member.parts) |part| switch (part.flag) {
            .any, .never => reportNode(member.node, "overrides", ctx),
            .unknown => reportNode(member.node, "overridden", ctx),
            .literal => literals.insert(part.primitive),
            .primitive => primitives.insert(part.primitive),
            .boolean_union, .other, .unresolved => {},
        };
    }
    reportUnresolved(members, ctx);
    // With a union member, only that member is reported, and only when a
    // primitive in the intersection covers all of its constituents.
    if (has_union) {
        for (members) |member| {
            if (member.parts.len < 2) continue;
            for (member.parts) |part| {
                if (part.flag != .literal or !primitives.contains(part.primitive)) break;
            } else reportNode(member.node, "primitiveOverridden", ctx);
        }
        return;
    }
    for (members) |member| {
        for (member.parts) |part| {
            if (part.flag == .primitive and literals.contains(part.primitive)) {
                reportNode(member.node, "primitiveOverridden", ctx);
            }
        }
    }
}

fn isInReturnTypePosition(node: NodeIndex, ctx: *const LintContext) bool {
    var n = node;
    var p = ctx.parentOf(n);
    while (p != .none) {
        const pt = ctx.nodeTag(p);
        if (pt == .ts_parenthesized_type or pt == .ts_union_type or
            pt == .ts_intersection_type or pt == .ts_array_type)
        {
            n = p;
            p = ctx.parentOf(p);
            continue;
        }
        if (pt == .ts_function_type or pt == .ts_constructor_type) {
            const data = ctx.nodeData(p);
            if (data.lhs == .none) return false;
            const fd = ctx.extraData(ast.FnData, @intFromEnum(data.lhs));
            return fd.body == n;
        }
        if (pt != .ts_type_annotation) return false;
        const ann_node = p;
        const owner = ctx.parentOf(ann_node);
        if (owner == .none) return false;
        const ot = ctx.nodeTag(owner);
        switch (ot) {
            .fn_decl, .async_fn_decl, .generator_fn_decl, .async_generator_fn_decl,
            .fn_expr, .async_fn_expr, .generator_fn_expr, .async_generator_fn_expr,
            .ts_declare_function => {
                const data = ctx.nodeData(owner);
                if (data.lhs == .none) return false;
                const fd = ctx.extraData(ast.FnData, @intFromEnum(data.lhs));
                return fd.return_type == ann_node;
            },
            .arrow_fn, .async_arrow_fn => {
                const data = ctx.nodeData(owner);
                if (data.lhs == .none) return false;
                const ad = ctx.extraData(ast.ArrowData, @intFromEnum(data.lhs));
                return ad.return_type == ann_node;
            },
            .method_def, .computed_method_def => {
                const data = ctx.nodeData(owner);
                if (data.rhs == .none) return false;
                const md = ctx.extraData(ast.MethodData, @intFromEnum(data.rhs));
                return md.return_type == ann_node;
            },
            .ts_call_signature, .ts_construct_signature, .ts_method_signature => return true,
            else => return false,
        }
    }
    return false;
}
