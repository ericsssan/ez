//! Type names of one file, resolved by declaration.
//!
//! A name means the declaration in the nearest enclosing scope, so a shadowed
//! alias or another function's type parameter is never mixed up with it.  Rules
//! that follow aliases, constraints and `extends` clauses through the syntax
//! tree look names up here, remember what each declaration answered, and stop
//! at a declaration that is already being followed.

const std = @import("std");
const parser = @import("es_parser");
const ast = parser.ast;
const NodeIndex = ast.NodeIndex;
const LintContext = @import("lint_context.zig").LintContext;

/// A question a rule asks of a declaration.  Each keeps its own answers.
pub const Query = enum {
    await_has_then,
    await_extends_promise,
    await_promise,
    await_non_promise,
    floating_promise,
    floating_promise_array,
    floating_promise_array_array,
    floating_promise_tuple,
    floating_extends_constructor,
    throw_extends_error,
    throw_error_like,
    reject_extends_error,
    reject_indexed,
    async_extends_promise,
    async_all_promise,
    async_contains_promise,
    misused_void_fn,
    misused_contains_promise,
    misused_void_annotation,
    misused_always_promise,
    return_function,
    return_promise_any,
    minus_number_like,
    for_in_array_like,
    delete_array_like,
    reduce_array_like,
    void_contains,
    void_annotation,
    void_return_node,
    readonly,
    readonly_inner,
    readonly_primitive,
    inherits_promise,
};

const Decls = std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(NodeIndex, std.ArrayList(NodeIndex)));

const Circularity = enum { open, no, yes };

const Answer = struct {
    value: u32,
    state: enum { open, provisional, done },
    /// Depth of the outermost open question the answer depends on.
    low: u32,
};

/// Nesting at which a declaration is no longer followed.
const max_depth = 1000;

pub const TypeNames = struct {
    arena: std.heap.ArenaAllocator,
    built: bool = false,
    /// Declarations by name and then by the node whose scope declares them.
    decls: Decls = .empty,
    /// The first block of each namespace, standing for all blocks merged with it.
    namespaces: Decls = .empty,
    circular: std.AutoHashMapUnmanaged(u64, Circularity) = .empty,
    answers: std.AutoHashMapUnmanaged(u64, Answer) = .empty,
    provisional: std.ArrayList(u64) = .empty,
    depth: u32 = 0,
    low: u32 = std.math.maxInt(u32),

    pub fn init(allocator: std.mem.Allocator) TypeNames {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *TypeNames) void {
        self.arena.deinit();
    }
};

fn index(ctx: *const LintContext) ?*TypeNames {
    const self = ctx.type_names orelse return null;
    if (!self.built) {
        self.built = true;
        build(self, ctx) catch {};
    }
    return self;
}

fn build(self: *TypeNames, ctx: *const LintContext) !void {
    const gpa = self.arena.allocator();
    for (0..ctx.ast.nodes.len) |i| {
        const node: NodeIndex = @enumFromInt(i);
        const name = declName(node, ctx) orelse continue;
        const owner = if (ctx.nodeTag(node) == .ts_type_parameter)
            ctx.parentOf(node)
        else if (ctx.nodeTag(node) == .class_expr)
            node
        else
            try ownerOf(self, node, ctx);
        const scopes = try self.decls.getOrPutValue(gpa, name, .empty);
        const list = try scopes.value_ptr.getOrPutValue(gpa, owner, .empty);
        try list.value_ptr.append(gpa, node);
    }
}

fn declName(node: NodeIndex, ctx: *const LintContext) ?[]const u8 {
    const data = ctx.nodeData(node);
    switch (ctx.nodeTag(node)) {
        .ts_type_alias_decl => {
            if (data.lhs == .none) return null;
            return ctx.tokenText(ctx.extraData(ast.TypeAliasData, @intFromEnum(data.lhs)).name);
        },
        .ts_interface_decl => {
            if (data.lhs == .none) return null;
            return ctx.tokenText(ctx.extraData(ast.InterfaceData, @intFromEnum(data.lhs)).name);
        },
        .ts_enum_decl => {
            if (data.lhs == .none) return null;
            return ctx.tokenText(ctx.extraData(ast.EnumData, @intFromEnum(data.lhs)).name);
        },
        .class_decl, .class_expr => {
            if (data.lhs == .none) return null;
            const name = ctx.extraData(ast.ClassData, @intFromEnum(data.lhs)).name;
            return if (name == .none) null else ctx.tokenText(ctx.nodeMainToken(name));
        },
        .ts_type_parameter => return ctx.tokenText(ctx.nodeMainToken(node)),
        else => return null,
    }
}

/// The node whose scope declares `node`.  Exported members of a namespace
/// belong to all blocks of that namespace.
fn ownerOf(self: *TypeNames, node: NodeIndex, ctx: *const LintContext) std.mem.Allocator.Error!NodeIndex {
    var parent = ctx.parentOf(node);
    var exported = false;
    while (parent != .none) : (parent = ctx.parentOf(parent)) {
        switch (ctx.nodeTag(parent)) {
            .export_named, .export_default_class, .export_default_fn => exported = true,
            else => break,
        }
    }
    if (exported and parent != .none) {
        const namespace = ctx.parentOf(parent);
        if (namespace != .none and isNamespace(namespace, ctx)) return try merged(self, namespace, ctx);
    }
    return parent;
}

fn isNamespace(node: NodeIndex, ctx: *const LintContext) bool {
    const tag = ctx.nodeTag(node);
    return tag == .ts_namespace_decl or tag == .ts_module_decl;
}

fn merged(self: *TypeNames, namespace: NodeIndex, ctx: *const LintContext) std.mem.Allocator.Error!NodeIndex {
    const gpa = self.arena.allocator();
    const name = ctx.tokenText(ctx.nodeMainToken(ctx.nodeData(namespace).lhs));
    const owner = try ownerOf(self, namespace, ctx);
    const scopes = try self.namespaces.getOrPutValue(gpa, name, .empty);
    const list = try scopes.value_ptr.getOrPutValue(gpa, owner, .empty);
    if (list.value_ptr.items.len == 0) try list.value_ptr.append(gpa, namespace);
    return list.value_ptr.items[0];
}

/// The declarations `name` stands for at `from`: one, or several when
/// interfaces or classes merge.  Empty when the file declares none.
pub fn find(from: NodeIndex, name: []const u8, ctx: *const LintContext) []const NodeIndex {
    const self = index(ctx) orelse return &.{};
    const scopes = self.decls.getPtr(name) orelse return &.{};
    var node = from;
    var last = from;
    while (node != .none) : (node = ctx.parentOf(node)) {
        if (scopes.get(node)) |list| return list.items;
        if (isNamespace(node, ctx)) {
            const block = merged(self, node, ctx) catch return &.{};
            if (scopes.get(block)) |list| return list.items;
        }
        last = node;
    }
    // A node without a parent link still sees the top level.
    const root: NodeIndex = @enumFromInt(0);
    if (last != root) if (scopes.get(root)) |list| return list.items;
    return &.{};
}

/// As `find`, for a type reference or `extends` entry.  `N.V` is looked up in
/// namespace `N`.
pub fn referenced(ref: NodeIndex, ctx: *const LintContext) []const NodeIndex {
    const data = ctx.nodeData(ref);
    if (ctx.nodeTag(ref) == .ts_type_reference and data.lhs != .none and ctx.nodeTag(data.lhs) == .member_expr) {
        const member = ctx.nodeData(data.lhs);
        if (member.rhs == .none or ctx.nodeTag(member.lhs) != .identifier) return &.{};
        const self = index(ctx) orelse return &.{};
        const namespace = namespaceNamed(self, ref, ctx.tokenText(ctx.nodeMainToken(member.lhs)), ctx) orelse return &.{};
        const scopes = self.decls.getPtr(ctx.tokenText(ctx.nodeMainToken(member.rhs))) orelse return &.{};
        return if (scopes.get(namespace)) |list| list.items else &.{};
    }
    return find(ref, ctx.tokenText(ctx.nodeMainToken(ref)), ctx);
}

fn namespaceNamed(self: *TypeNames, from: NodeIndex, name: []const u8, ctx: *const LintContext) ?NodeIndex {
    const scopes = self.namespaces.getPtr(name) orelse return null;
    var node = from;
    while (node != .none) : (node = ctx.parentOf(node)) {
        if (scopes.get(node)) |list| return list.items[0];
    }
    return null;
}

fn first(decls: []const NodeIndex, tag: ast.Node.Tag, ctx: *const LintContext) ?NodeIndex {
    for (decls) |decl| if (ctx.nodeTag(decl) == tag) return decl;
    return null;
}

/// The first interface declaration among `decls`.
pub fn interfaceIn(decls: []const NodeIndex, ctx: *const LintContext) ?NodeIndex {
    return first(decls, .ts_interface_decl, ctx);
}

/// The `extends` entries of an interface.
pub fn heritage(decl: NodeIndex, ctx: *const LintContext) []const u32 {
    const id = ctx.extraData(ast.InterfaceData, @intFromEnum(ctx.nodeData(decl).lhs));
    if (id.extends_start >= id.extends_end or id.extends_end > ctx.ast.extra_data.len) return &.{};
    return ctx.ast.extra_data[id.extends_start..id.extends_end];
}

/// What an alias or a constrained type parameter stands for.
pub const Target = struct {
    decl: NodeIndex,
    type_node: NodeIndex,
    /// It depends on itself, which TypeScript resolves to `any`.
    circular: bool,
};

fn targetIn(decls: []const NodeIndex, ctx: *const LintContext) ?Target {
    for (decls) |decl| {
        const type_node = bodyOf(decl, ctx);
        if (type_node == .none) continue;
        return .{ .decl = decl, .type_node = type_node, .circular = isCircular(decl, ctx) };
    }
    return null;
}

/// The alias body or constraint a type reference stands for.
pub fn target(ref: NodeIndex, ctx: *const LintContext) ?Target {
    return targetIn(referenced(ref, ctx), ctx);
}

/// As `target`, for a name read at `from`.
pub fn targetNamed(from: NodeIndex, name: []const u8, ctx: *const LintContext) ?Target {
    return targetIn(find(from, name, ctx), ctx);
}

/// The alias a type reference names, unless it is circular.
pub fn alias(ref: NodeIndex, ctx: *const LintContext) ?Target {
    const found = target(ref, ctx) orelse return null;
    if (found.circular or ctx.nodeTag(found.decl) != .ts_type_alias_decl) return null;
    return found;
}

pub const Parameter = struct {
    decl: NodeIndex,
    /// `.none` when there is none, or when it is circular.
    constraint: NodeIndex,
};

/// The type parameter `name` stands for at `from`.
pub fn typeParameter(from: NodeIndex, name: []const u8, ctx: *const LintContext) ?Parameter {
    const decl = first(find(from, name, ctx), .ts_type_parameter, ctx) orelse return null;
    const constraint = if (isCircular(decl, ctx)) .none else ctx.nodeData(decl).lhs;
    return .{ .decl = decl, .constraint = constraint };
}

/// Whether `f` holds for one of the interface declarations among `decls`.
pub fn anyInterface(
    decls: []const NodeIndex,
    query: Query,
    comptime f: fn (NodeIndex, *const LintContext) bool,
    ctx: *const LintContext,
) bool {
    for (decls) |decl| {
        if (ctx.nodeTag(decl) == .ts_interface_decl and ask(bool, query, decl, false, decl, f, ctx)) return true;
    }
    return false;
}

/// The first class declaration or expression among `decls`.
pub fn classIn(decls: []const NodeIndex, ctx: *const LintContext) ?NodeIndex {
    for (decls) |decl| switch (ctx.nodeTag(decl)) {
        .class_decl, .class_expr => return decl,
        else => {},
    };
    return null;
}

pub fn classData(decl: NodeIndex, ctx: *const LintContext) ast.ClassData {
    return ctx.extraData(ast.ClassData, @intFromEnum(ctx.nodeData(decl).lhs));
}

pub fn interfaceData(decl: NodeIndex, ctx: *const LintContext) ast.InterfaceData {
    return ctx.extraData(ast.InterfaceData, @intFromEnum(ctx.nodeData(decl).lhs));
}

/// The body of the alias declared by `decl`, unless it is circular.
pub fn aliasBody(decl: NodeIndex, ctx: *const LintContext) ?NodeIndex {
    if (ctx.nodeTag(decl) != .ts_type_alias_decl or isCircular(decl, ctx)) return null;
    return bodyOf(decl, ctx);
}

fn bodyOf(decl: NodeIndex, ctx: *const LintContext) NodeIndex {
    return switch (ctx.nodeTag(decl)) {
        .ts_type_alias_decl => ctx.extraData(ast.TypeAliasData, @intFromEnum(ctx.nodeData(decl).lhs)).type_node,
        .ts_type_parameter => ctx.nodeData(decl).lhs,
        else => .none,
    };
}

/// True when following the alias or constraint leads back to one already being
/// followed, through unions, intersections and indexed accesses.  Recursion
/// through an object, function, array or tuple type is not a cycle.
pub fn isCircular(decl: NodeIndex, ctx: *const LintContext) bool {
    const self = index(ctx) orelse return true;
    return follow(self, decl, false, 0, ctx);
}

/// `element` is set under an indexed access, which reaches into the array or
/// tuple the declaration stands for.
fn follow(self: *TypeNames, decl: NodeIndex, element: bool, depth: u32, ctx: *const LintContext) bool {
    const key = @as(u64, @intFromEnum(decl)) << 1 | @intFromBool(element);
    if (self.circular.get(key)) |state| return state != .no;
    if (depth >= max_depth) return true;
    self.circular.put(self.arena.allocator(), key, .open) catch return true;
    const result = visit(self, bodyOf(decl, ctx), element, depth, ctx);
    self.circular.put(self.arena.allocator(), key, if (result) .yes else .no) catch return true;
    return result;
}

fn visit(self: *TypeNames, node: NodeIndex, element: bool, depth: u32, ctx: *const LintContext) bool {
    if (node == .none) return false;
    const data = ctx.nodeData(node);
    return switch (ctx.nodeTag(node)) {
        .ts_parenthesized_type => visit(self, data.lhs, element, depth, ctx),
        .ts_union_type, .ts_intersection_type => visitRange(self, data, element, depth, ctx),
        .ts_type_reference => blk: {
            switch (ctx.ast.tokenTag(ctx.nodeMainToken(node))) {
                .number_literal, .bigint_literal, .string_literal, .kw_true, .kw_false, .minus => break :blk false,
                else => {},
            }
            for (referenced(node, ctx)) |decl| {
                if (bodyOf(decl, ctx) != .none) break :blk follow(self, decl, element, depth + 1, ctx);
            }
            break :blk false;
        },
        .ts_indexed_access_type => visit(self, data.lhs, true, depth, ctx) or visit(self, data.rhs, false, depth, ctx),
        .ts_array_type => element and visit(self, data.lhs, false, depth, ctx),
        .ts_tuple_type => element and visitRange(self, data, false, depth, ctx),
        else => false,
    };
}

fn visitRange(self: *TypeNames, data: ast.Node.Data, element: bool, depth: u32, ctx: *const LintContext) bool {
    const start = @intFromEnum(data.lhs);
    const end = @intFromEnum(data.rhs);
    if (start > end or end > ctx.ast.extra_data.len) return false;
    for (ctx.ast.extra_data[start..end]) |raw| {
        if (visit(self, @enumFromInt(raw), element, depth, ctx)) return true;
    }
    return false;
}

/// Answers are a bool, a node or type id, or one of these that may be missing.
fn encode(comptime T: type, value: T) u32 {
    return switch (@typeInfo(T)) {
        .bool => @intFromBool(value),
        .@"enum" => @intFromEnum(value),
        .optional => |o| if (value) |v| encode(o.child, v) else std.math.maxInt(u32) - 1,
        else => @compileError("unsupported answer"),
    };
}

fn decode(comptime T: type, value: u32) T {
    return switch (@typeInfo(T)) {
        .bool => value != 0,
        .@"enum" => @enumFromInt(value),
        .optional => |o| if (value == std.math.maxInt(u32) - 1) null else decode(o.child, value),
        else => @compileError("unsupported answer"),
    };
}

/// Whether `name`, read at `from`, is `Promise` or a class or interface that
/// extends it, however far up.
pub fn extendsPromise(from: NodeIndex, name: []const u8, ctx: *const LintContext) bool {
    return std.mem.eql(u8, name, "Promise") or anyExtendsPromise(find(from, name, ctx), ctx);
}

fn anyExtendsPromise(decls: []const NodeIndex, ctx: *const LintContext) bool {
    for (decls) |decl| switch (ctx.nodeTag(decl)) {
        .class_decl, .class_expr, .ts_interface_decl => {
            if (ask(bool, .inherits_promise, decl, false, decl, parentExtendsPromise, ctx)) return true;
        },
        else => {},
    };
    return false;
}

fn parentExtendsPromise(decl: NodeIndex, ctx: *const LintContext) bool {
    if (ctx.nodeTag(decl) == .ts_interface_decl) {
        for (heritage(decl, ctx)) |raw| {
            const ref: NodeIndex = @enumFromInt(raw);
            if (std.mem.eql(u8, ctx.tokenText(ctx.nodeMainToken(ref)), "Promise")) return true;
            if (anyExtendsPromise(referenced(ref, ctx), ctx)) return true;
        }
        return false;
    }
    var parent = classData(decl, ctx).super_class;
    while (parent != .none) switch (ctx.nodeTag(parent)) {
        .grouping_expr, .ts_instantiation_expr => parent = ctx.nodeData(parent).lhs,
        .identifier => return extendsPromise(decl, ctx.tokenText(ctx.nodeMainToken(parent)), ctx),
        else => return false,
    };
    return false;
}

/// Answers `query` for `decl` by calling `f` on `node`, once per file.  Asked
/// again while being answered, the answer is `negative`.
pub fn ask(
    comptime T: type,
    query: Query,
    decl: NodeIndex,
    negative: T,
    node: NodeIndex,
    comptime f: fn (NodeIndex, *const LintContext) T,
    ctx: *const LintContext,
) T {
    switch (open(T, query, decl, negative, ctx)) {
        .known => |value| return value,
        .new => |question| return close(T, question, f(node, ctx), negative, ctx),
    }
}

pub const Question = struct { key: u64, outer_low: u32 };

/// The two halves of `ask`, for walkers that take more than a node.
pub fn open(
    comptime T: type,
    query: Query,
    decl: NodeIndex,
    negative: T,
    ctx: *const LintContext,
) union(enum) { known: T, new: Question } {
    const self = index(ctx) orelse return .{ .known = negative };
    const key = @as(u64, @intFromEnum(query)) << 32 | @intFromEnum(decl);
    if (self.answers.get(key)) |answer| {
        if (answer.state != .done) self.low = @min(self.low, answer.low);
        return .{ .known = decode(T, answer.value) };
    }
    if (self.depth >= max_depth) {
        self.low = 0;
        return .{ .known = negative };
    }
    self.answers.put(self.arena.allocator(), key, .{ .value = encode(T, negative), .state = .open, .low = self.depth }) catch
        return .{ .known = negative };
    const question: Question = .{ .key = key, .outer_low = self.low };
    self.low = std.math.maxInt(u32);
    self.depth += 1;
    return .{ .new = question };
}

pub fn close(comptime T: type, question: Question, value: T, negative: T, ctx: *const LintContext) T {
    const self = ctx.type_names.?;
    self.depth -= 1;
    // It rests on a question further out that is still open.
    const tentative = self.low < self.depth;
    const answer = self.answers.getPtr(question.key).?;
    answer.value = encode(T, value);
    answer.state = if (tentative) .provisional else .done;
    answer.low = self.low;
    if (tentative) self.provisional.append(self.arena.allocator(), question.key) catch {};
    self.low = if (tentative) @min(question.outer_low, self.low) else question.outer_low;
    if (self.depth == 0) {
        // A positive answer holds whatever was assumed on the way.  A negative
        // one holds when the outermost answer is negative too.
        const all_hold = encode(T, value) == encode(T, negative);
        for (self.provisional.items) |key| {
            const entry = self.answers.getPtr(key) orelse continue;
            if (all_hold or entry.value != encode(T, negative)) {
                entry.state = .done;
            } else {
                _ = self.answers.remove(key);
            }
        }
        self.provisional.clearRetainingCapacity();
        self.low = std.math.maxInt(u32);
    }
    return value;
}
