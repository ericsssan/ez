//! es-parser resolves a type reference to a parameter of the same name, as in
//! `(T: number): T => 0` (ericsssan/es-parser#150). For typescript-eslint a type
//! reference never means a parameter, so this moves it to the next symbol of that
//! name. Run it on a semantic result before anything reads its references.

const std = @import("std");
const es_parser = @import("es_parser");
const Ast = es_parser.ast.Ast;
const SemanticResult = es_parser.semantic.SemanticResult;
const Refs = @FieldType(SemanticResult, "references");
const Symbols = @FieldType(SemanticResult, "symbols");
const SymbolId = std.meta.Child(@TypeOf(@as(Refs, undefined).list.items(.symbol_id)));

pub fn rebind(allocator: std.mem.Allocator, tree: *const Ast, sem: *SemanticResult) std.mem.Allocator.Error!void {
    const refs = sem.references.list.slice();
    const symbols = &sem.symbols;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    // The symbols that are not parameters, by name. Built for the first reference to move.
    var by_name: ?std.StringHashMapUnmanaged(std.ArrayList(SymbolId)) = null;
    var left: std.ArrayList(SymbolId) = .empty;

    for (refs.items(.kind), refs.items(.symbol_id), refs.items(.scope_id), refs.items(.node_id)) |kind, *symbol_id, scope_id, node_id| {
        if (kind != .type_read or symbol_id.* == .none) continue;
        if (symbols.getBindingKind(symbol_id.*) != .parameter) continue;
        if (isTypeofOperand(tree, node_id)) continue;

        if (by_name == null) {
            by_name = .empty;
            for (0..symbols.count()) |i| {
                const id: SymbolId = @enumFromInt(i);
                if (symbols.getBindingKind(id) == .parameter) continue;
                const entry = try by_name.?.getOrPutValue(scratch, symbols.getName(id), .empty);
                try entry.value_ptr.append(scratch, id);
            }
        }
        const candidates = if (by_name.?.get(symbols.getName(symbol_id.*))) |list| list.items else &.{};

        try left.append(scratch, symbol_id.*);
        symbol_id.* = .none;
        var scope = scope_id;
        search: while (true) {
            for (candidates) |id| {
                if (symbols.getScope(id) != scope) continue;
                symbol_id.* = id;
                symbols.markRead(id);
                break :search;
            }
            const parent = sem.scopes.parent(scope);
            if (!parent.isValid() or parent == scope) break;
            scope = parent;
        }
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

/// `typeof a` means the parameter itself.
fn isTypeofOperand(tree: *const Ast, node: es_parser.ast.NodeIndex) bool {
    const token = tree.nodes.items(.main_token)[@intFromEnum(node)];
    return token > 0 and tree.tokens.items(.tag)[token - 1] == .kw_typeof;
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
        if (i < count) symbols.setRefRange(@enumFromInt(i), .{ .start = start, .end = start + length });
        start += length;
    }
    for (ids, 0..) |id, ref| {
        const bucket = if (id == .none) count else id.toInt();
        out[next[bucket]] = @enumFromInt(ref);
        next[bucket] += 1;
    }
}
