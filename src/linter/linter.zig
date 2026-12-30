const std = @import("std");
const parser = @import("es_parser");
const ast_mod = parser.ast;
const Ast = ast_mod.Ast;
const NodeIndex = ast_mod.NodeIndex;
const semantic_mod = parser.semantic;
const SemanticResult = semantic_mod.SemanticResult;
const lint_context_mod = @import("lint_context.zig");
const LintContext = lint_context_mod.LintContext;
const LintDiagnostic = lint_context_mod.LintDiagnostic;
const registry = @import("native/registry.zig");
const Config = @import("config.zig").Config;
const RuleSeverity = @import("config.zig").RuleSeverity;
const inline_disable = @import("inline_disable.zig");
const InlineDisables = inline_disable.InlineDisables;
const ColumnIndex = @import("../column_index.zig").ColumnIndex;
const Language = parser.token.Language;
const RuleLang = @import("native/rule.zig").Lang;

// ── Comptime Dispatch Table ───────────────────────────────────────
//
// Optimization #1: CSR-format dispatch table mapping NodeTag → [rule_indices].
//
// Instead of iterating all ~212 rules per node and checking each rule's
// `relevant_tags`, we invert the mapping at comptime:
//
//   dispatch_offsets[tag_int]..dispatch_offsets[tag_int+1]
//   → indices into dispatch_data[] → rule indices for that tag
//
// Rules with `relevant_tags = [_]{}` (empty, symbol-only) are excluded from
// the node walk entirely.
// Rules without any `relevant_tags` declaration run on every node.
//
// Reduces hot-loop work from O(212 rules/node) to O(1–3 rules/node).

const DISPATCH_TOTAL: usize = countDispatchEntries();

fn countDispatchEntries() usize {
    @setEvalBranchQuota(100_000);
    var total: usize = 0;
    inline for (registry.all_rules) |Rule| {
        if (@hasDecl(Rule, "relevant_tags")) {
            total += Rule.relevant_tags.len; // 0 for symbol-only rules
        } else {
            total += 256; // no filter → runs on every tag
        }
    }
    return total;
}

/// CSR dispatch table: per-NodeTag rule index lists.
const DispatchTable = struct {
    /// offsets[tag_int]..offsets[tag_int+1] bounds the entry slice in data[].
    offsets: [257]u32,
    /// Rule indices (u16: supports up to 65535 rules).
    data: [DISPATCH_TOTAL]u16,
};

const dispatch_table: DispatchTable = buildDispatch();

fn buildDispatch() DispatchTable {
    @setEvalBranchQuota(500_000);
    var d: DispatchTable = undefined;

    // First pass: count rules per tag value.
    var counts: [256]u32 = @splat(0);
    inline for (registry.all_rules) |Rule| {
        if (@hasDecl(Rule, "relevant_tags")) {
            if (Rule.relevant_tags.len > 0) {
                inline for (Rule.relevant_tags) |rt| {
                    counts[@intFromEnum(rt)] += 1;
                }
            }
            // len == 0: symbol-only rule, skip node walk
        } else {
            // No relevant_tags decl → run on every node.
            var t: usize = 0;
            while (t < 256) : (t += 1) counts[t] += 1;
        }
    }

    // Build CSR offsets.
    var running: u32 = 0;
    var t: usize = 0;
    while (t < 256) : (t += 1) {
        d.offsets[t] = running;
        running += counts[t];
    }
    d.offsets[256] = running;

    // Second pass: fill data with rule indices.
    // fill[] tracks the current insertion point per tag (starts at offsets[tag]).
    var fill: [256]u32 = undefined;
    var fi: usize = 0;
    while (fi < 256) : (fi += 1) fill[fi] = d.offsets[fi];

    inline for (registry.all_rules, 0..) |Rule, rule_idx| {
        if (@hasDecl(Rule, "relevant_tags")) {
            if (Rule.relevant_tags.len > 0) {
                inline for (Rule.relevant_tags) |rt| {
                    const ti = @intFromEnum(rt);
                    d.data[fill[ti]] = @intCast(rule_idx);
                    fill[ti] += 1;
                }
            }
        } else {
            var ti: usize = 0;
            while (ti < 256) : (ti += 1) {
                d.data[fill[ti]] = @intCast(rule_idx);
                fill[ti] += 1;
            }
        }
    }

    return d;
}

// ── Comptime Metadata Arrays ─────────────────────────────────────
//
// All rule metadata is materialized into flat arrays at comptime.
// Runtime code uses plain `for` loops over these arrays — no `inline for`,
// no binary bloat, better icache behavior.

const RunFn = fn (NodeIndex, *const LintContext) void;
const SymbolFn = fn (*const LintContext) void;
const Category = @import("native/rule.zig").Category;

const run_fns: [registry.count]*const RunFn = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]*const RunFn = undefined;
    for (registry.all_rules, 0..) |Rule, i| arr[i] = &Rule.run;
    break :blk arr;
};

pub const default_severities: [registry.count]RuleSeverity = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]RuleSeverity = undefined;
    for (registry.all_rules, 0..) |Rule, i|
        arr[i] = RuleSeverity.fromSeverity(Rule.meta.default_severity);
    break :blk arr;
};

const symbol_fns: [registry.count]?*const SymbolFn = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]?*const SymbolFn = undefined;
    for (registry.all_rules, 0..) |Rule, i|
        arr[i] = if (@hasDecl(Rule, "runOnSymbols")) &Rule.runOnSymbols else null;
    break :blk arr;
};

/// Drops what the last rule call was given.
inline fn startRule(ctx: *const LintContext) void {
    if (ctx.cannot_tell) |flag| flag.* = false;
    if (ctx.slices) |arena| _ = arena.reset(.retain_capacity);
}

/// A node-phase rule call. Rules are only called through this and
/// `runSymbolRule`: what one call was given does not silence the next.
inline fn runNodeRule(ctx: *const LintContext, rule_idx: usize, node: NodeIndex) void {
    startRule(ctx);
    run_fns[rule_idx](node, ctx);
}

/// A symbol-phase rule call; see `runNodeRule`.
inline fn runSymbolRule(ctx: *const LintContext, fn_ptr: *const SymbolFn) void {
    startRule(ctx);
    fn_ptr(ctx);
}

const needs_semantic_flags: [registry.count]bool = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]bool = undefined;
    for (registry.all_rules, 0..) |Rule, i|
        arr[i] = @hasDecl(Rule, "runOnSymbols") or
            (@hasDecl(Rule, "needs_semantic") and Rule.needs_semantic);
    break :blk arr;
};

const needs_cfg_flags: [registry.count]bool = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]bool = undefined;
    for (registry.all_rules, 0..) |Rule, i|
        arr[i] = @hasDecl(Rule, "needs_cfg") and Rule.needs_cfg;
    break :blk arr;
};

const needs_ref_ranges_flags: [registry.count]bool = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]bool = undefined;
    for (registry.all_rules, 0..) |Rule, i|
        arr[i] = @hasDecl(Rule, "needs_ref_ranges") and Rule.needs_ref_ranges;
    break :blk arr;
};

/// Per-rule language filter — from RuleMeta.lang (defaults to .all).
const lang_flags: [registry.count]RuleLang = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]RuleLang = undefined;
    for (registry.all_rules, 0..) |Rule, i| arr[i] = Rule.meta.lang;
    break :blk arr;
};

pub const rule_names: [registry.count][]const u8 = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count][]const u8 = undefined;
    for (registry.all_rules, 0..) |Rule, i| arr[i] = Rule.meta.name;
    break :blk arr;
};

pub const rule_categories: [registry.count]Category = blk: {
    @setEvalBranchQuota(10_000);
    var arr: [registry.count]Category = undefined;
    for (registry.all_rules, 0..) |Rule, i| arr[i] = Rule.meta.category;
    break :blk arr;
};

// ── Public API ────────────────────────────────────────────────────

/// Returns true when the rule's language filter matches the given language.
inline fn langMatches(rule_lang: RuleLang, file_lang: Language) bool {
    return switch (rule_lang) {
        .all => true,
        .ts_only => file_lang.isTs(),
        .js_only => !file_lang.isTs(),
    };
}

/// Run all registered lint rules against the given AST and semantic result.
///
/// When `config` is non-null, rules whose severity is `off` are skipped
/// and the configured severity overrides the rule's default.
/// Rules whose `lang` filter does not match `language` are skipped entirely.
///
/// Returns an owned slice of diagnostics. The caller owns the memory.
/// @returns owned
pub fn lint(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    semantic: *const SemanticResult,
    config: ?*const Config,
    language: Language,
) ![]const LintDiagnostic {
    return lintWithPath(allocator, tree, semantic, config, language, "");
}

pub fn lintWithPath(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    semantic: *const SemanticResult,
    config: ?*const Config,
    language: Language,
    file_path: []const u8,
) ![]const LintDiagnostic {
    return lintFile(allocator, tree, semantic, config, language, .{ .path = file_path });
}

/// What the linter needs to know about a file besides its tree.
pub const FileInfo = struct {
    path: []const u8 = "",
    /// Parsed as CommonJS, which declares the CommonJS globals.
    commonjs: bool = false,
    /// The lexer's comments, which `/* global */` directives are read from.
    comments: inline_disable.Comments = .{},
};

pub fn lintFile(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    semantic: *const SemanticResult,
    config: ?*const Config,
    language: Language,
    file: FileInfo,
) ![]const LintDiagnostic {
    const file_path = file.path;
    // The earlier illegal-instruction hazard on generator+class+yield combos
    // was traced to specific rule bugs (require-yield, extraData OOB) which
    // are now fixed — no need to force safety back on in the hot loop.
    @setRuntimeSafety(false);

    var diagnostics: std.ArrayList(LintDiagnostic) = .empty;
    errdefer diagnostics.deinit(allocator);

    var inline_globals = try inline_disable.parseGlobals(allocator, tree.source, file.comments, tree);
    defer inline_globals.deinit(allocator);

    // Compute per-node min/max-token tables so nodeSpan() can return the full
    // subtree extent rather than just the main_token's position.  ESLint's
    // diagnostic span is `node.range = [first-child-token, last-child-token]`;
    // for BinaryExpression/MemberExpression/CallExpression the main_token is
    // the operator/dot/callee — start-from-main_token would point to the
    // wrong column and surface as a differential mismatch on every diag.
    //
    // Forward pass over parent_indices (children have smaller indices than
    // parents, so each subtree-min/max is finalized before propagating up).
    const n = tree.nodes.len;
    const node_min_toks: []u32 = try allocator.alloc(u32, n);
    defer allocator.free(node_min_toks);
    @memcpy(node_min_toks, tree.nodes.items(.main_token));
    const node_max_toks: []u32 = try allocator.alloc(u32, n);
    defer allocator.free(node_max_toks);
    @memcpy(node_max_toks, tree.nodes.items(.main_token));
    // Built lazily when semantic.parent_indices is empty; freed at function exit.
    var parent_override: ?[]u32 = null;
    defer if (parent_override) |p| allocator.free(p);
    {
        // Prefer semantic.parent_indices when available; otherwise build a
        // parents array so node-walk-only rules (which don't trigger
        // needsSemantic) still get correct nodeSpan starts AND parentOf() works.
        const NONE = std.math.maxInt(u32);
        const parents: []const u32 = if (semantic.parent_indices.len == n)
            semantic.parent_indices
        else blk: {
            const p = try @import("es_parser").parent_builder.buildParentsOnly(tree, allocator);
            parent_override = p;
            break :blk p;
        };
        if (parents.len == n) {
            for (1..n) |i| {
                const p = parents[i];
                if (p == NONE) continue;
                if (node_max_toks[i] > node_max_toks[p]) node_max_toks[p] = node_max_toks[i];
                if (node_min_toks[i] < node_min_toks[p]) node_min_toks[p] = node_min_toks[i];
            }
        }
    }

    // Lazily-initialized TS type checker.  Only allocated when a
    // type-aware rule (no-unsafe-*, etc.) actually queries types.
    var checker_storage: ?@import("ez_checker").Checker = null;
    var cannot_tell = false;
    var slices = std.heap.ArenaAllocator.init(allocator);
    defer slices.deinit();
    var memo: LintContext.Memo = .empty;
    defer memo.deinit(allocator);
    defer if (checker_storage) |*c| c.deinit();

    // Per-lint-call module cache for cross-file type resolution.
    // Only created when a file_path is provided.
    const ModuleCache = @import("../module_cache.zig").ModuleCache;
    var mc_storage: ?ModuleCache = if (file_path.len > 0) ModuleCache.init(allocator) else null;
    defer if (mc_storage) |*mc| mc.deinit();

    var positions = ColumnIndex.init(allocator, tree.source, &.{});
    defer positions.deinit();

    var ctx = LintContext{
        .positions = &positions,
        .ast = tree,
        .semantic = semantic,
        .diagnostics = &diagnostics,
        .allocator = allocator,
        .language = language,
        .settings = if (config) |cfg| cfg.settings else null,
        .language_options = if (config) |cfg| cfg.language_options else null,
        .inline_globals = inline_globals,
        .comments = file.comments,
        .commonjs = file.commonjs,
        .node_max_toks = node_max_toks,
        .node_min_toks = node_min_toks,
        .checker_storage = &checker_storage,
        .cannot_tell = if (hasConditionalType(tree)) &cannot_tell else null,
        .slices = &slices,
        .memo = &memo,
        .file_path = file_path,
        .module_resolver = if (mc_storage) |*mc| mc.asModuleResolver() else null,
        .parent_indices_override = if (parent_override) |p| p else null,
    };

    // ── Phase 1: AST node walk (CSR dispatch) ─────────────────
    const node_count: u32 = @intCast(tree.nodes.len);
    var i: u32 = 0;
    while (i < node_count) : (i += 1) {
        const idx = NodeIndex.fromInt(i);
        const tag_int: u32 = @intFromEnum(tree.nodeTag(idx));
        const start = dispatch_table.offsets[tag_int];
        const end = dispatch_table.offsets[tag_int + 1];

        for (dispatch_table.data[start..end]) |rule_idx| {
            if (!langMatches(lang_flags[rule_idx], language)) continue;
            const sev = if (config) |cfg|
                cfg.rule_severity_table[rule_idx]
            else
                default_severities[rule_idx];

            if (sev != .off) {
                ctx.severity_override = sev.toSeverity();
                ctx.current_rule_index = @intCast(rule_idx);
                ctx.rule_options = if (config) |cfg| cfg.rule_options[rule_idx] else null;
                ctx.rule_options2 = if (config) |cfg| cfg.rule_options2[rule_idx] else null;
                ctx.rule_options_all = if (config) |cfg| cfg.rule_options_all[rule_idx] else null;
                runNodeRule(&ctx, rule_idx, idx);
            }
        }
        ctx.severity_override = null;
        ctx.rule_options = null;
        ctx.rule_options2 = null;
    }

    // ── Phase 2: Symbol-phase rules ───────────────────────────
    for (0..registry.count) |rule_idx| {
        if (!langMatches(lang_flags[rule_idx], language)) continue;
        const fn_ptr = symbol_fns[rule_idx] orelse continue;
        const sev = if (config) |cfg|
            cfg.rule_severity_table[rule_idx]
        else
            default_severities[rule_idx];

        if (sev != .off) {
            ctx.severity_override = sev.toSeverity();
            ctx.current_rule_index = @intCast(rule_idx);
            ctx.rule_options = if (config) |cfg| cfg.rule_options[rule_idx] else null;
            ctx.rule_options_all = if (config) |cfg| cfg.rule_options_all[rule_idx] else null;
            runSymbolRule(&ctx, fn_ptr);
        }
    }
    ctx.severity_override = null;
    ctx.rule_options = null;
    ctx.rule_options_all = null;

    return diagnostics.toOwnedSlice(allocator);
}

fn hasConditionalType(tree: *const Ast) bool {
    for (0..tree.nodes.len) |i| {
        if (tree.nodeTag(NodeIndex.fromInt(@intCast(i))) == .ts_conditional_type) return true;
    }
    return false;
}

/// Run one symbol-phase rule in isolation, bypassing the inline_globals
/// scan and node_max_toks table that `lint()` builds for every call.
/// Reports fall back to single-token spans (which is what symbol-phase
/// rules emit anyway). Useful when a host has already run semantic and
/// wants a fast pre-pass for native rules at parse time.
/// @returns owned
pub fn lintSymbolRuleOnly(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    semantic: *const SemanticResult,
    language: Language,
    rule_name: []const u8,
) ![]const LintDiagnostic {
    @setRuntimeSafety(false);

    var rule_idx: usize = registry.count;
    inline for (registry.all_rules, 0..) |Rule, i| {
        if (std.mem.eql(u8, Rule.meta.name, rule_name)) rule_idx = i;
    }
    if (rule_idx >= registry.count) return error.UnknownRule;
    if (!langMatches(lang_flags[rule_idx], language)) return &[_]LintDiagnostic{};
    const fn_ptr = symbol_fns[rule_idx] orelse return &[_]LintDiagnostic{};

    var diagnostics: std.ArrayList(LintDiagnostic) = .empty;
    errdefer diagnostics.deinit(allocator);

    var positions = ColumnIndex.init(allocator, tree.source, &.{});
    defer positions.deinit();

    var ctx = LintContext{
        .positions = &positions,
        .ast = tree,
        .semantic = semantic,
        .diagnostics = &diagnostics,
        .allocator = allocator,
        .language = language,
        .settings = null,
        .language_options = null,
        .node_max_toks = &[_]u32{},
    };
    ctx.severity_override = .@"error";
    ctx.current_rule_index = @intCast(rule_idx);
    runSymbolRule(&ctx, fn_ptr);

    return diagnostics.toOwnedSlice(allocator);
}

/// Run a named subset of native rules — both node-walk (Phase 1) and
/// symbol-phase (Phase 2). Intended as the parse-time fast-path for
/// rules where native parity has been validated; the host is then
/// responsible for skipping those rule names in any JS worker batch
/// so we don't double-emit.
///
/// Names that don't match a registered rule are silently skipped.
/// @returns owned
pub fn lintRulesByName(
    allocator: std.mem.Allocator,
    tree: *const Ast,
    semantic: *const SemanticResult,
    language: Language,
    file: FileInfo,
    rule_names_to_run: []const []const u8,
) ![]const LintDiagnostic {
    @setRuntimeSafety(false);

    // Resolve names → rule indices. O(n × m) but n ≤ 64 and m ≤ 250.
    var enabled: [registry.count]bool = @splat(false);
    var any_enabled = false;
    for (rule_names_to_run) |want| {
        inline for (registry.all_rules, 0..) |Rule, i| {
            if (std.mem.eql(u8, Rule.meta.name, want)) {
                enabled[i] = true;
                any_enabled = true;
            }
        }
    }
    if (!any_enabled) return &[_]LintDiagnostic{};

    var diagnostics: std.ArrayList(LintDiagnostic) = .empty;
    errdefer diagnostics.deinit(allocator);

    var inline_globals = try inline_disable.parseGlobals(allocator, tree.source, file.comments, tree);
    defer inline_globals.deinit(allocator);

    // Same node_min/max-toks pass as `lint()`. Required for any node-walk
    // rule that reads ctx.nodeSpan() — start/end come from the subtree-min
    // and subtree-max of main tokens, respectively.
    const n = tree.nodes.len;
    const node_min_toks: []u32 = try allocator.alloc(u32, n);
    defer allocator.free(node_min_toks);
    @memcpy(node_min_toks, tree.nodes.items(.main_token));
    const node_max_toks: []u32 = try allocator.alloc(u32, n);
    defer allocator.free(node_max_toks);
    @memcpy(node_max_toks, tree.nodes.items(.main_token));
    var parent_override2: ?[]u32 = null;
    defer if (parent_override2) |p| allocator.free(p);
    {
        // Prefer semantic.parent_indices when available; otherwise build a
        // parents array so node-walk-only rules (which don't trigger
        // needsSemantic) still get correct nodeSpan starts AND parentOf() works.
        const NONE = std.math.maxInt(u32);
        const parents: []const u32 = if (semantic.parent_indices.len == n)
            semantic.parent_indices
        else blk: {
            const p = try @import("es_parser").parent_builder.buildParentsOnly(tree, allocator);
            parent_override2 = p;
            break :blk p;
        };
        if (parents.len == n) {
            for (1..n) |i| {
                const p = parents[i];
                if (p == NONE) continue;
                if (node_max_toks[i] > node_max_toks[p]) node_max_toks[p] = node_max_toks[i];
                if (node_min_toks[i] < node_min_toks[p]) node_min_toks[p] = node_min_toks[i];
            }
        }
    }

    var checker_storage: ?@import("ez_checker").Checker = null;
    var cannot_tell = false;
    var slices = std.heap.ArenaAllocator.init(allocator);
    defer slices.deinit();
    defer if (checker_storage) |*c| c.deinit();

    var memo: LintContext.Memo = .empty;
    defer memo.deinit(allocator);

    var positions = ColumnIndex.init(allocator, tree.source, &.{});
    defer positions.deinit();

    var ctx = LintContext{
        .positions = &positions,
        .ast = tree,
        .semantic = semantic,
        .diagnostics = &diagnostics,
        .allocator = allocator,
        .language = language,
        .settings = null,
        .language_options = null,
        .inline_globals = inline_globals,
        .comments = file.comments,
        .node_max_toks = node_max_toks,
        .node_min_toks = node_min_toks,
        .checker_storage = &checker_storage,
        .memo = &memo,
        .cannot_tell = if (hasConditionalType(tree)) &cannot_tell else null,
        .slices = &slices,
        .parent_indices_override = if (parent_override2) |p| p else null,
    };

    // Phase 1: node walk via CSR dispatch.
    const node_count: u32 = @intCast(tree.nodes.len);
    var i: u32 = 0;
    while (i < node_count) : (i += 1) {
        const idx = NodeIndex.fromInt(i);
        const tag_int: u32 = @intFromEnum(tree.nodeTag(idx));
        const start = dispatch_table.offsets[tag_int];
        const end = dispatch_table.offsets[tag_int + 1];
        for (dispatch_table.data[start..end]) |rule_idx| {
            if (!enabled[rule_idx]) continue;
            if (!langMatches(lang_flags[rule_idx], language)) continue;
            ctx.severity_override = .@"error";
            ctx.current_rule_index = @intCast(rule_idx);
            ctx.rule_options = null;
            ctx.rule_options2 = null;
            runNodeRule(&ctx, rule_idx, idx);
        }
    }
    ctx.severity_override = null;

    // Phase 2: symbol-phase rules.
    for (0..registry.count) |rule_idx| {
        if (!enabled[rule_idx]) continue;
        if (!langMatches(lang_flags[rule_idx], language)) continue;
        const fn_ptr = symbol_fns[rule_idx] orelse continue;
        ctx.severity_override = .@"error";
        ctx.current_rule_index = @intCast(rule_idx);
        ctx.rule_options = null;
        runSymbolRule(&ctx, fn_ptr);
    }
    ctx.severity_override = null;

    return diagnostics.toOwnedSlice(allocator);
}

/// Returns true if any rule requiring semantic data is enabled.
/// This covers:
///   - Rules with `runOnSymbols` (symbol-phase rules)
///   - Rules with `pub const needs_semantic = true` (node-walk rules that
///     call ctx.symbols() / ctx.scopes() / ctx.references() inside run())
///
/// When false, callers may skip SemanticAnalyzer.analyze() and pass
/// SemanticResult.initEmpty() instead, saving ~10% of per-file time.
pub fn needsSemantic(config: ?*const Config) bool {
    for (0..registry.count) |rule_idx| {
        if (!needs_semantic_flags[rule_idx]) continue;
        const sev = if (config) |cfg|
            cfg.rule_severity_table[rule_idx]
        else
            default_severities[rule_idx];
        if (sev != .off) return true;
    }
    return false;
}

/// Returns true when any active rule calls symbols.getRefRange().
/// When false, the buildRefRanges counting sort can be skipped entirely.
pub fn configNeedsRefRanges(config: ?*const Config) bool {
    for (0..registry.count) |rule_idx| {
        if (!needs_ref_ranges_flags[rule_idx]) continue;
        const sev = if (config) |cfg|
            cfg.rule_severity_table[rule_idx]
        else
            default_severities[rule_idx];
        if (sev != .off) return true;
    }
    return false;
}

/// Free a diagnostics slice and all fix texts it contains.
/// Call instead of plain allocator.free(diags) to avoid leaking fix strings,
/// message-data entries, and per-entry value copies.
pub fn freeDiagnostics(allocator: std.mem.Allocator, diagnostics: []const LintDiagnostic) void {
    for (diagnostics) |d| {
        if (d.fix) |fix| allocator.free(fix.text);
        freeDiagnosticMessageData(allocator, d);
        if (d.suggestions) |sugs| {
            for (sugs) |s| {
                if (s.fix.text.len > 0) allocator.free(s.fix.text);
            }
            allocator.free(sugs);
        }
    }
    allocator.free(diagnostics);
}

/// Release the owned message-data entries and values. The keys are borrowed.
pub fn freeDiagnosticMessageData(allocator: std.mem.Allocator, diagnostic: LintDiagnostic) void {
    if (diagnostic.message_data) |data| {
        for (data) |entry| allocator.free(entry.val);
        allocator.free(data);
    }
}

/// Filter diagnostics by inline disable directives.
/// Returns a new owned slice with suppressed diagnostics removed.
/// Consumes `diagnostics`: frees the input slice AND frees the metadata
/// (fix.text, message_data, suggestions) of any diagnostics that get
/// dropped by an inline disable.  Kept diagnostics are transferred to
/// the returned slice with their metadata intact.
///
/// Caller no longer needs to free `diagnostics` after this call — only
/// the returned slice via `freeDiagnostics`.
pub fn filterByInlineDisables(
    allocator: std.mem.Allocator,
    diagnostics: []const LintDiagnostic,
    disables: *const InlineDisables,
    _: []const u32,
    _: []const u8,
) ![]const LintDiagnostic {
    if (disables.directives.len == 0) {
        // No directives → just hand back the input as-is (transfer ownership
        // by duping the slice header; caller frees the new one, but the
        // metadata pointers are shared.  We immediately free the original
        // slice so only the new one is in play.)
        const out = try allocator.dupe(LintDiagnostic, diagnostics);
        allocator.free(diagnostics);
        return out;
    }

    var filtered: std.ArrayList(LintDiagnostic) = .empty;
    errdefer filtered.deinit(allocator);

    for (diagnostics) |diag| {
        const rn = if (diag.rule_index < rule_names.len) rule_names[diag.rule_index] else "";
        const override = disables.severityAt(diag.span.start, rn);
        if (override != .off) {
            var kept = diag;
            if (override) |severity| {
                kept.severity = if (severity == .warn) .warning else .@"error";
            }
            try filtered.append(allocator, kept);
        } else {
            // Dropping this one — free its metadata now.
            if (diag.fix) |fix| allocator.free(fix.text);
            freeDiagnosticMessageData(allocator, diag);
            if (diag.suggestions) |sugs| {
                for (sugs) |s| {
                    if (s.fix.text.len > 0) allocator.free(s.fix.text);
                }
                allocator.free(sugs);
            }
        }
    }

    allocator.free(diagnostics);
    return filtered.toOwnedSlice(allocator);
}
