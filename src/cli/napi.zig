const std = @import("std");
const parser = @import("es_parser");
const js_buffer = @import("../js_buffer.zig");
const layout = parser.layout;
const Lexer = parser.Lexer;
const parser_mod = @import("es_parser");

inline fn tokenizeMaybeFused(alloc: std.mem.Allocator, source: []const u8, language: Language) !Lexer.TokenizeResult {
    return Lexer.tokenizeWithLanguage(alloc, source, language);
}
const parent_builder = @import("es_parser").parent_builder;
const traversal_builder = @import("traversal_builder.zig");
const semantic_mod = @import("es_parser").semantic;
const event_resolver = @import("es_parser").event_resolver;
const type_refs = @import("../type_refs.zig");
const type_ffi = @import("type_ffi.zig");
const Language = parser.token.Language;
const linter_root = @import("../linter/root.zig");
const linter_mod = linter_root.linter;

// Thread-local arena for lint — allocated once per thread, reset between calls.
// Avoids mmap/munmap per lint() call.
threadlocal var tl_lint_arena: std.heap.ArenaAllocator = undefined;
threadlocal var tl_lint_arena_ready: bool = false;

fn getLintArena() *std.heap.ArenaAllocator {
    if (!tl_lint_arena_ready) {
        tl_lint_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        tl_lint_arena_ready = true;
    }
    return &tl_lint_arena;
}

// Thread-local arena for semantic analysis intermediate data (HashMaps, ArrayLists).
// Reused across parse calls (reset, not deinit) to avoid repeated mmap/munmap overhead.
// Only the compact serialized output is written to the bump region; this arena holds
// the transient analysis structures that are discarded after serialization.
threadlocal var tl_sem_arena: std.heap.ArenaAllocator = undefined;
threadlocal var tl_sem_arena_ready: bool = false;

// Second thread-local arena used by the CFG worker thread when scope/cfg run in
// parallel (EZ_PARALLEL_SEM=1). Each thread reuses its own arena across parses;
// the CFG one is touched only by the spawned worker so there's no contention.
threadlocal var tl_cfg_arena: std.heap.ArenaAllocator = undefined;
threadlocal var tl_cfg_arena_ready: bool = false;

// Streaming-sem worker context. Sem worker waits for `ast_ready`, runs the
// streaming analyzer, then runs `writeSemanticData` against its OWN bump
// partition (`worker_backing`) — disjoint from the parser/main bump partition
// — so both threads write to non-overlapping byte ranges of the JS buffer
// concurrently. Main thread joins before stack unwinds.
const StreamSemCtx = struct {
    arena_alloc: std.mem.Allocator,
    worker_backing: *js_buffer.JsBufferAllocator,
    buf_ptr: [*]u8,
    ast_view: *@import("es_parser").ast.Ast,
    events_pub: *std.atomic.Value(usize),
    parse_done: *std.atomic.Value(bool),
    ast_ready: *std.atomic.Value(bool),
    cap_hint: usize,
    globals: []const u8,
    parent_indices: ?[]const u32 = null,         // set by main once parent_builder finishes
    parent_indices_ready: *std.atomic.Value(bool),
    /// Pre-computed node_depths offset (main thread runs this in parallel with
    /// the worker's analyzer to soak up some of main's idle wait at join).
    /// 0 means worker should compute depths itself.
    node_depths_offset: u32 = 0,
    /// Pre-computed tag→nodes CSR. When non-null the worker uses these offsets
    /// directly instead of running its own counting sort over node_tags.
    tag_csr: ?js_buffer.TagNodeCsrResult = null,
    /// If set, the worker spin-waits on this atomic before reading `tag_csr`.
    /// Used when main runs computeTagNodeCsr AFTER signaling parents_ready
    /// (in parallel with worker scope CSRs and main UTF-16/tok_cmt) — keeps
    /// the 1.9 ms tag_csr cost off the critical pre-fire path.
    tag_csr_ready: ?*std.atomic.Value(bool) = null,
    actual_node_count: u32 = 0,                    // set by main after parse returns
    actual_node_tags: ?[]const @import("es_parser").ast.Node.Tag = null, // ditto
    semantic_data_offset: u32 = 0,                 // result: where SemanticHeader landed
    err: ?anyerror = null,
    /// Main writes here when its writeCfgGraph finishes; worker reads at end of
    /// writeSem to populate the cfg_graph_offset header field.
    main_cfg_graph_offset: u32 = 0,
    /// Worker stores `&sem_result` here right after `event_resolver.resolveFull`
    /// returns, then signals `analyzer_done`. Main reads `cpr =
    /// sem_result.code_path_result` (read-only after analyzer) and runs
    /// writeCfgGraph in parallel with the trav_join wait, hiding the ~4 ms
    /// CFG cost off the worker's tail.
    analyzer_done: ?*std.atomic.Value(bool) = null,
    sem_result_ptr: ?*const semantic_mod.SemanticResult = null,
    /// Worker stores the finished sem result BY VALUE here at the end (its
    /// `sem_result` stack local dies on return, so the pointer above can't be
    /// read post-join). Main stashes it for facade parse-reuse after the join.
    /// Backed by the sem arena (tl_sem_arena), valid until the next parse.
    sem_value: ?semantic_mod.SemanticResult = null,
    /// Main signals after writeCfgGraph stores its offset in
    /// `main_cfg_graph_offset`; worker spin-waits on this inside writeSem
    /// just before its own writeCfgGraph call and adopts the offset.
    cfg_done: ?*std.atomic.Value(bool) = null,
    /// Set by main (before it releases every flag above and joins) when
    /// parseImpl is leaving through an error. The worker must not start new
    /// work after seeing it.
    abort: *std.atomic.Value(bool),
};

fn streamSemEntry(ctx: *StreamSemCtx) void {
    var ts0: std.c.timespec = undefined;
    var ts1: std.c.timespec = undefined;
    var ts2: std.c.timespec = undefined;
    var ts3: std.c.timespec = undefined;
    var ts4: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts0);
    // Spin for parser to publish ast_view (pointers + capacity).
    while (!ctx.ast_ready.load(.acquire)) {
        // If parse failed before publishing ast_view, parse_done fires first.
        // A successful parse sets ast_ready and then parse_done, so both may
        // have landed since the loop condition read ast_ready: re-check it,
        // or the worker exits on a good parse and main waits on
        // analyzer_done forever.
        if (ctx.parse_done.load(.acquire)) {
            if (ctx.ast_ready.load(.acquire)) break;
            if (ctx.analyzer_done) |a| a.store(true, .release);
            return;
        }
        std.atomic.spinLoopHint();
    }
    _ = std.c.clock_gettime(.MONOTONIC, &ts1);
    var sem_result = event_resolver.resolveFull(
        ctx.arena_alloc,
        ctx.ast_view,
        ctx.ast_view.scope_events,
        .{
            .globals = ctx.globals,
            // Allocate CFG adjacency pools from the worker's bump partition so
            // writeCfgGraph can publish them in-place without a rebuild copy.
            .cfg_pool_alloc = ctx.worker_backing.allocator(),
        },
    ) catch |e| {
        ctx.err = e;
        // Main spin-waits on analyzer_done; release it (sem_result_ptr stays
        // null, so main skips its writeCfgGraph).
        if (ctx.analyzer_done) |a| a.store(true, .release);
        return;
    };
    type_refs.rebind(ctx.arena_alloc, ctx.ast_view, &sem_result) catch |e| {
        ctx.err = e;
        if (ctx.analyzer_done) |a| a.store(true, .release);
        return;
    };
    _ = std.c.clock_gettime(.MONOTONIC, &ts2);
    // Publish sem_result so main can run writeCfgGraph in parallel with main's
    // trav_join wait. cpr is read-only after analyzer; main only reads it.
    if (ctx.analyzer_done) |a| {
        ctx.sem_result_ptr = &sem_result;
        a.store(true, .release);
    }
    // `sem_result` lives in this frame and main reads it through
    // sem_result_ptr until it signals cfg_done, so never return before then.
    defer if (ctx.analyzer_done != null) {
        if (ctx.cfg_done) |c| {
            while (!c.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    // Wait for parent_builder on main; writeSemanticData needs parent_indices.
    while (!ctx.parent_indices_ready.load(.acquire)) std.atomic.spinLoopHint();
    if (ctx.abort.load(.acquire)) return;
    const parents = ctx.parent_indices orelse {
        ctx.err = error.NoParents;
        return;
    };
    // computeLoopBodyExitability mutates `loop_exit_reachable` based on `node_reachable`.
    // Must run before writeSemanticData reads them. Owns the sem result so it's safe
    // to do here on the worker thread.
    if (ctx.actual_node_tags) |_| {
        // we need the full Ast for computeLoopBodyExitability — main publishes
        // a final view via ast_view (the parser updates the Ast struct in place
        // when it returns; main thread then publishes parent_indices_ready,
        // which guarantees the writes are visible to us).
    }
    _ = std.c.clock_gettime(.MONOTONIC, &ts3);
    semantic_mod.computeLoopBodyExitabilityPub(
        ctx.ast_view, sem_result.loop_exit_reachable, sem_result.node_reachable,
    );
    // Publish analyzer outputs so main can run writeCfgGraph in parallel with
    // the worker's other writeSem phases. Main will patch cfg_graph_offset in
    // the header after both threads complete.
    if (js_buffer.writeSemanticData(
        ctx.buf_ptr,
        ctx.worker_backing,
        &sem_result,
        ctx.actual_node_count,
        ctx.actual_node_tags orelse return,
        parents,
        ctx.node_depths_offset,
        ctx.tag_csr,
        0,
        ctx.tag_csr_ready,
        if (ctx.tag_csr_ready != null) &ctx.tag_csr else null,
        ctx.cfg_done,
        if (ctx.cfg_done != null) &ctx.main_cfg_graph_offset else null,
    )) |off| {
        ctx.semantic_data_offset = off;
    } else |e| {
        ctx.err = e;
    }
    // Hand the finished sem result to main (by value) for facade parse-reuse.
    // The arrays live in the sem arena (valid until the next parse); the struct
    // copy survives this worker's return.
    ctx.sem_value = sem_result;
    _ = std.c.clock_gettime(.MONOTONIC, &ts4);
    if (std.c.getenv("EZ_TRACE_SEM")) |_| {
        const ms = struct {
            fn d(a: std.c.timespec, b: std.c.timespec) f64 {
                return @as(f64, @floatFromInt((b.sec - a.sec) * std.time.ns_per_s + (b.nsec - a.nsec))) / 1e6;
            }
        };
        std.debug.print("[sem] wait_ast={d:.2} analyzer={d:.2} wait_parents={d:.2} loop_exit+writeSem={d:.2}\n", .{
            ms.d(ts0, ts1), ms.d(ts1, ts2), ms.d(ts2, ts3), ms.d(ts3, ts4),
        });
    }
}

fn getSemArena() *std.heap.ArenaAllocator {
    if (!tl_sem_arena_ready) {
        tl_sem_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        tl_sem_arena_ready = true;
    }
    return &tl_sem_arena;
}

fn getCfgArena() *std.heap.ArenaAllocator {
    if (!tl_cfg_arena_ready) {
        tl_cfg_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        tl_cfg_arena_ready = true;
    }
    return &tl_cfg_arena;
}

// ── Debug memory probe — exported to JS for per-call Zig accounting ──
//
// Reports the total bytes currently held in Zig-side long-lived arenas
// (just tl_lint_arena for now — sem_arena is per-call with deinit so it
// returns its memory when the function stack unwinds).  JS callers can
// compare before/after to see whether ez.node itself is accumulating.
pub export fn ez_zig_memory_used() u64 {
    if (!tl_lint_arena_ready) return 0;
    return @intCast(tl_lint_arena.queryCapacity());
}

fn napiZigMemoryUsed(env: n.Env, _: n.CallbackInfo) callconv(.c) ?n.Value {
    const bytes = ez_zig_memory_used();
    var result: n.Value = undefined;
    // napi_create_double handles the full 53-bit safe-integer range, enough
    // to report multi-GB retained sizes without needing BigInt plumbing.
    if (n.napi_create_double(env, @floatFromInt(bytes), &result) != n.OK) return null;
    return result;
}

// ── Layer 1: Core C ABI ──────────────────────────────────────────
// Called directly by Bun FFI and indirectly via NAPI wrappers.

/// Parse source into the provided buffer using zero-copy bump allocation.
///
/// Buffer layout: `[Header 64B][bump region → ... gap ... ← source text]`
/// JS writes source at `buf[source_start..source_start+source_len]`.
/// Parser allocates nodes/tokens/extra_data forward from offset 64.
///
/// Returns total bytes used (header + bump region), or 0 on error.
/// On success, the BufferHeader at offset 0 contains all SoA array offsets.
pub export fn ez_parse(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    lang: u8,
) u32 {
    return parseImpl(buf_ptr, buf_len, source_start, source_len, parseOptionsFromLang(lang), &.{}) catch 0;
}

/// Lean parse: lex + parse only — no semantic analysis, no parent
/// indices, no traversal, no UTF-16 conversion, no node positions, no
/// comment marshalling, no line_starts. Apples-to-apples vs other
/// "parser-only" NAPI bindings (oxc-parser parseSync, etc.). Returns
/// total bytes used, or 0 on error. The JS side gets a buffer with the
/// AST nodes/tokens/extra_data populated and nothing else; downstream
/// passes (sem, lint, line/col) must be invoked separately as needed.
pub export fn ez_parse_lean(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    lang: u8,
) u32 {
    return parseLeanImpl(buf_ptr, buf_len, source_start, source_len, lang) catch 0;
}

fn parseLeanImpl(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    lang: u32,
) !u32 {
    if (source_start + source_len > buf_len) return 0;
    if (source_start < js_buffer.HEADER_SIZE) return 0;

    const raw_source = buf_ptr[source_start .. source_start + source_len];
    const bom = js_buffer.stripBom(raw_source);
    const source = bom.text;
    var parse_options = parseOptionsFromLang(lang);
    parse_options.emit_events = false;

    var backing = js_buffer.JsBufferAllocator.init(buf_ptr, source_start);
    const alloc = backing.allocator();

    const lex_result = try Lexer.tokenizeWithOptions(alloc, source, parse_options.language, parse_options.is_module);
    const tree = try parser_mod.Parser.parseWithOptions(alloc, source, lex_result.tokens.slice(), parse_options);
    _ = tree; // emitted into bump

    // Lean: no header populated — JS layer that calls this entry should
    // not attempt to read the AST as a structured AstView. Used for raw
    // throughput measurement vs other parse-only NAPI bindings.
    @memset(buf_ptr[0..js_buffer.HEADER_SIZE], 0);

    return backing.bytesUsed();
}

fn parseImpl(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    parse_options: parser_mod.Parser.ParseOptions,
    globals: []const u8,
) !u32 {
    if (source_start + source_len > buf_len) return 0;
    if (source_start < js_buffer.HEADER_SIZE) return 0;

    // Source text is already in the buffer tail, written by JS.
    const raw_source = buf_ptr[source_start .. source_start + source_len];
    const bom = js_buffer.stripBom(raw_source);
    const source = bom.text;
    const language = parse_options.language;
    // Only TS-family files can have type-aware rules, so only they pay the
    // stash (tokens clone) that powers facade parse-reuse. JS parses skip it.
    const stash_for_types = language == .ts or language == .tsx or language == .dts;

    // Streaming-sem decision: spawn the sem worker BEFORE parse so it can
    // consume events as the parser publishes them. Bump partition: main
    // thread gets the LOW half, worker gets the HIGH half (right before
    // source). Both bumps allocate independently — no locking, full
    // overlap of writeSemanticData with main's tail (UTF-16, spans, header).
    const stream_disabled: bool = blk: {
        if (std.c.getenv("EZ_NO_STREAM_SEM")) |v| {
            if (v[0] == '1' and v[1] == 0) break :blk true;
        }
        break :blk false;
    };
    const stream_threshold: usize = blk: {
        if (std.c.getenv("EZ_STREAM_SEM_THRESHOLD")) |v| {
            var nv: usize = 0;
            var i: usize = 0;
            while (v[i] != 0 and v[i] >= '0' and v[i] <= '9') : (i += 1) {
                nv = nv * 10 + @as(usize, @intCast(v[i] - '0'));
            }
            if (nv > 0) break :blk nv;
        }
        break :blk 100 * 1024; // 100 KB default
    };
    const use_stream_sem = !stream_disabled and source.len >= stream_threshold;

    // Bump partition. When streaming: main bump = [HEADER .. mid), worker
    // bump = [mid .. source_start). The split point is biased toward the
    // worker because writeSemanticData (which the worker runs) tends to
    // produce more bytes than the parser's AST/tokens output. Empirically
    // a 40/60 split (main/worker) avoids exhausting either side on real
    // inputs; this can be tuned per workload.
    const total_bump: u32 = source_start - js_buffer.HEADER_SIZE;
    // Parser needs ~50% of total bump for tokens+AST+events+extra_data+
    // parent_indices+traversal arrays. Sem worker (writeSemanticData incl.
    // CFG graph + scope/sym/ref CSRs) needs less. Empirically 60/40 split
    // works on typescript.js (8.7 MB source → ~265 MB bump).
    // 75/25 split: main now also runs writeCfgGraph (~60 MB peak on
    // typescript.js), so it needs the larger half.  Worker's remaining
    // writeSem (scope CSRs, decl_sym, header) fits comfortably in 25%.
    const bump_split: u32 = if (use_stream_sem)
        js_buffer.HEADER_SIZE + (total_bump * 3 / 4)
    else
        source_start;
    var backing = js_buffer.JsBufferAllocator.initRange(buf_ptr, js_buffer.HEADER_SIZE, bump_split);
    var worker_backing = if (use_stream_sem)
        js_buffer.JsBufferAllocator.initRange(buf_ptr, bump_split, source_start)
    else
        js_buffer.JsBufferAllocator.initRange(buf_ptr, source_start, source_start); // unused
    const alloc = backing.allocator();

    const trace_main: bool = std.c.getenv("EZ_TRACE_MAIN") != null;
    const TraceTs = struct {
        fn now() std.c.timespec {
            var ts: std.c.timespec = undefined;
            _ = std.c.clock_gettime(.MONOTONIC, &ts);
            return ts;
        }
        fn ms(a: std.c.timespec, b: std.c.timespec) f64 {
            return @as(f64, @floatFromInt((b.sec - a.sec) * std.time.ns_per_s + (b.nsec - a.nsec))) / 1e6;
        }
    };
    const t_start = if (trace_main) TraceTs.now() else undefined;

    // Tokenize — token arrays land in the main bump region.
    const lex_result = tokenizeMaybeFused(alloc, source, language) catch |e| return e;
    const t_lex_end = if (trace_main) TraceTs.now() else undefined;
    var lex_tokens = lex_result.tokens;

    // Streaming atomics (only used when use_stream_sem == true).
    var s_events_pub: std.atomic.Value(usize) = .init(0);
    var s_parse_done: std.atomic.Value(bool) = .init(false);
    var s_ast_ready: std.atomic.Value(bool) = .init(false);
    var s_parents_ready: std.atomic.Value(bool) = .init(false);
    var s_tag_csr_ready: std.atomic.Value(bool) = .init(false);
    var s_analyzer_done: std.atomic.Value(bool) = .init(false);
    var s_cfg_done: std.atomic.Value(bool) = .init(false);
    var s_utf16_done: std.atomic.Value(bool) = .init(false);
    var s_abort: std.atomic.Value(bool) = .init(false);
    var s_ast_view: @import("es_parser").ast.Ast = undefined;
    // Lex already complete — use actual token count as exact upper bound,
    // not the source.len/5 over-estimate.
    const s_cap_hint: usize = lex_tokens.len + 64;

    // Sem worker (spawned only when streaming).
    const stream_arena_ptr_ = if (use_stream_sem) blk: {
        const ap = getSemArena();
        _ = ap.reset(.retain_capacity);
        break :blk ap;
    } else null;
    var stream_sem_ctx: StreamSemCtx = if (use_stream_sem) .{
        .arena_alloc = stream_arena_ptr_.?.allocator(),
        .worker_backing = &worker_backing,
        .buf_ptr = buf_ptr,
        .ast_view = &s_ast_view,
        .events_pub = &s_events_pub,
        .parse_done = &s_parse_done,
        .ast_ready = &s_ast_ready,
        .cap_hint = s_cap_hint,
        .globals = globals,
        .parent_indices_ready = &s_parents_ready,
        .tag_csr_ready = &s_tag_csr_ready,
        .analyzer_done = &s_analyzer_done,
        .cfg_done = &s_cfg_done,
        .abort = &s_abort,
    } else undefined;
    const stream_sem_thread: ?std.Thread = if (use_stream_sem) blk: {
        const t = std.Thread.spawn(.{}, streamSemEntry, .{&stream_sem_ctx}) catch break :blk null;
        break :blk t;
    } else null;

    // The sem worker and the traversal thread hold pointers into this stack
    // frame (contexts, atomics, `tree`, both bump allocators). Every error
    // return below must stop and join them first; otherwise they keep running
    // on a dead frame and read and write whatever the caller puts there next.
    // Main sets each `live_*` to null once it has joined that thread itself.
    var live_sem_thread: ?std.Thread = stream_sem_thread;
    var live_trav_thread: ?std.Thread = null;
    errdefer {
        s_abort.store(true, .release);
        // The traversal thread may be parked on utf16_done; it checks abort
        // after the wait. Join it before releasing tag_csr_ready so the
        // worker never reads a tag CSR that is still being written.
        s_utf16_done.store(true, .release);
        if (live_trav_thread) |t| t.join();
        // Release every wait the sem worker can be parked on, then join it.
        s_parse_done.store(true, .release);
        s_parents_ready.store(true, .release);
        s_tag_csr_ready.store(true, .release);
        s_cfg_done.store(true, .release);
        if (live_sem_thread) |t| t.join();
    }

    // Parse — with streaming hooks when the worker is up so events are
    // published incrementally to the sem worker; otherwise sequential.
    var tree = blk: {
        if (use_stream_sem and stream_sem_thread != null) {
            const t = parser_mod.Parser.parseWithOptions(alloc, source, lex_tokens.slice(), parse_options) catch |e| return e;
            // Signal worker: full AST and all events are now available.
            s_ast_view = t;
            s_ast_ready.store(true, .release);
            s_events_pub.store(t.scope_events.len, .release);
            s_parse_done.store(true, .release);
            break :blk t;
        }
        break :blk parser_mod.Parser.parseWithOptions(alloc, source, lex_tokens.slice(), parse_options) catch |e| return e;
    };
    const t_parse_end = if (trace_main) TraceTs.now() else undefined;

    // TSX parsing can rewrite the tokens and change their count.
    const tokens = tree.tokens;

    // Spawn buildTraversal IMMEDIATELY after parse so it overlaps with main's
    // pre-fire chain (parents_only + depths + tag_csr) and the subsequent
    // UTF-16 / tok_cmt / writeCfgGraph block.  Was previously spawned after
    // parents_ready — moving the spawn ~2.5 ms earlier directly shrinks the
    // trav_join wait.  buildTraversal needs only `tree` (final at parse_end);
    // it doesn't touch any of main's pre-fire outputs.
    //
    // Trav thread also runs buildNodeSpans after main signals s_utf16_done —
    // fully removes node_spans (~3.2 ms) from main's critical path.
    const TraversalJob = struct {
        tree: *const @import("es_parser").ast.Ast,
        alloc: std.mem.Allocator,
        node_count: u32 = 0,
        tok_tags: []const @import("es_parser").token.Tag = &.{},
        tok_starts: []u32 = &.{},
        tok_ends_ptr: *[]u32,
        source: []const u8 = "",
        utf16_done: ?*std.atomic.Value(bool) = null,
        // tag_csr handoff: aux sub-thread inside buildTraversalParallel runs
        // computeTagNodeCsr in parallel with main's pre-fire/utf16, signals
        // tag_csr_ready early so worker doesn't spin.
        buf_ptr: [*]u8 = undefined,
        backing: ?*js_buffer.JsBufferAllocator = null,
        tag_csr_out: ?*?js_buffer.TagNodeCsrResult = null,
        tag_csr_ready: ?*std.atomic.Value(bool) = null,
        abort: ?*std.atomic.Value(bool) = null,
        result: traversal_builder.TraversalResult = undefined,
        node_pos: ?js_buffer.NodeSpansResult = null,
        err: ?anyerror = null,
        fn run(self: *@This()) void {
            const r = traversal_builder.buildTraversalParallel(
                self.tree,
                self.alloc,
            ) catch |e| {
                self.err = e;
                return;
            };
            // tag_csr: compute inline now that it's no longer inside
            // buildTraversalParallel. Signal ready so stream_sem worker can proceed.
            if (self.tag_csr_ready != null) {
                if (self.backing) |tag_backing| {
                    if (self.tag_csr_out) |tag_out| {
                        if (js_buffer.computeTagNodeCsr(self.buf_ptr, tag_backing, self.tree.nodes.items(.tag))) |csr| {
                            tag_out.* = csr;
                        } else |_| {}
                    }
                }
                self.tag_csr_ready.?.store(true, .release);
            }
            self.result = r;
            if (self.utf16_done) |a| {
                while (!a.load(.acquire)) std.atomic.spinLoopHint();
                // Main released utf16_done only to let this thread exit: the
                // token arrays buildNodeSpans reads were never published.
                if (self.abort) |ab| if (ab.load(.acquire)) return;
                const np = js_buffer.buildNodeSpans(
                    self.alloc,
                    self.tree.nodes.items(.tag),
                    self.tok_tags,
                    self.tok_starts,
                    self.tok_ends_ptr.*,
                    r.pre_order,
                    self.tree.node_end_toks,
                    r.min_tok,
                    self.node_count,
                    self.source,
                ) catch |e| {
                    self.err = e;
                    return;
                };
                self.node_pos = np;
            }
        }
    };
    var trav_tok_ends_slot: []u32 = &.{};
    var trav_job: TraversalJob = .{
        .tree = &tree,
        .alloc = alloc,
        .node_count = @intCast(tree.nodes.len),
        .tok_tags = tokens.items(.tag),
        .tok_starts = tokens.items(.start),
        .tok_ends_ptr = &trav_tok_ends_slot,
        .source = source,
        .utf16_done = if (use_stream_sem and stream_sem_thread != null) &s_utf16_done else null,
        .buf_ptr = buf_ptr,
        .backing = if (use_stream_sem and stream_sem_thread != null) &backing else null,
        .tag_csr_out = if (use_stream_sem and stream_sem_thread != null) &stream_sem_ctx.tag_csr else null,
        .tag_csr_ready = if (use_stream_sem and stream_sem_thread != null) &s_tag_csr_ready else null,
        .abort = if (use_stream_sem and stream_sem_thread != null) &s_abort else null,
    };
    const trav_thread: ?std.Thread = if (use_stream_sem and stream_sem_thread != null)
        std.Thread.spawn(.{}, TraversalJob.run, .{&trav_job}) catch null
    else
        null;
    live_trav_thread = trav_thread;
    // If the traversal thread failed to spawn, the synchronous fallback below
    // never publishes tag_csr, and the semantic worker waits on this flag
    // forever. Release it here: the worker then builds without it.
    if (trav_thread == null and use_stream_sem and stream_sem_thread != null)
        s_tag_csr_ready.store(true, .release);

    // Streaming-sem fast path: produce JUST the parents array first (~0.3ms),
    // unblock the worker so it can run writeSemanticData, then build the
    // remaining traversal data in parallel with the worker.
    var stream_parents_for_worker: []u32 = &.{};
    var t_parents_only_end: std.c.timespec = undefined;
    var t_depths_end: std.c.timespec = undefined;
    var t_tag_csr_end: std.c.timespec = undefined;
    if (use_stream_sem and stream_sem_thread != null) {
        stream_parents_for_worker = try parent_builder.buildParentsOnly(&tree, alloc);
        if (trace_main) t_parents_only_end = TraceTs.now();
        s_ast_view = tree;
        stream_sem_ctx.actual_node_count = @intCast(tree.nodes.len);
        stream_sem_ctx.actual_node_tags = tree.nodes.items(.tag);
        stream_sem_ctx.parent_indices = stream_parents_for_worker;
        if (js_buffer.computeNodeDepths(buf_ptr, &backing, stream_parents_for_worker, @intCast(tree.nodes.len))) |off| {
            stream_sem_ctx.node_depths_offset = off;
        } else |_| {}
        if (trace_main) t_depths_end = TraceTs.now();
        // tag_csr now runs on trav_thread's aux sub-thread (in parallel with
        // main's UTF-16 / tok_cmt / writeCfgGraph and worker scope CSRs).
        // Main signals parents_ready immediately after parents_only + depths
        // — worker starts ~1.9 ms sooner than when tag_csr was here.  The aux
        // sub-thread signals s_tag_csr_ready when done; worker spin-waits on
        // it inside writeSemanticData.
        s_parents_ready.store(true, .release);
        if (trace_main) t_tag_csr_end = t_depths_end;
    }
    const t_parents_ready = if (trace_main) TraceTs.now() else undefined;
    var traversal: traversal_builder.TraversalResult = undefined;
    if (trav_thread == null) {
        traversal = try traversal_builder.buildTraversal(&tree, alloc);
    }
    // Offsets that depend on traversal are computed AFTER the join below
    // (right before buildNodeSpans). Use undefined sentinel for now.
    var parent_indices_offset: u32 = undefined;
    var pre_order_offset: u32 = undefined;
    var post_order_offset: u32 = undefined;
    var dfs_events_offset: u32 = undefined;
    var resolved_parent_offset: u32 = undefined;
    var type_overrides_offset: u32 = undefined;
    var parent_kind_offset: u32 = undefined;

    var semantic_data_offset: u32 = 0;
    const stream_sem_handled: bool = use_stream_sem and stream_sem_thread != null;

    // Invalidate any prior facade reuse stash now, so an early return below
    // can't leave the previous file's stash live for a later openReuse. The
    // actual stash happens at the end (stashLastParse); token starts are kept
    // in byte form (the UTF-16 conversion writes a separate array), so no clone.
    //
    // Always invalidate — not just for TS/TSX/DTS. JS parses never call
    // stashLastParse below, so if we skip the invalidate, the previous TS
    // parse's stash stays live with tl_last_ast pointing at its (old) AST.
    // A subsequent openReuseImpl then finds tl_tagged_gen matching the new
    // JS gen but returns the wrong (TS) AST → Checker.init() on the wrong
    // parents → infinite loop in enclosingScopeIdx.
    type_ffi.invalidateReuseStash();
    // Worker was already given parents + signaled (above). Don't join yet —
    // main does UTF-16/spans/header next, then joins.

    // Sequential / parallel-cfg fallback (small files): use the post-parse arena.
    const sem_arena_ptr = getSemArena();
    if (!stream_sem_handled) _ = sem_arena_ptr.reset(.retain_capacity);

    // Parallel scope+cfg analysis: spawn cfg worker, run scope on this thread,
    // join, combineParts. Saves ~max(0, cfg_time - thread_overhead) ms when
    // cfg analysis runs concurrently with scope analysis.
    //
    // Gate by event count: thread spawn costs ~50-100us on macOS, so the
    // crossover is around a few thousand events. Below that, sequential wins
    // (no thread overhead). Set EZ_NO_PARALLEL_SEM=1 to disable; set
    // EZ_PARALLEL_SEM_THRESHOLD=<n> to override the default 5000 event gate.
    const env_disabled: bool = blk: {
        if (std.c.getenv("EZ_NO_PARALLEL_SEM")) |v| {
            if (v[0] == '1' and v[1] == 0) break :blk true;
        }
        break :blk false;
    };
    const ev_count: usize = tree.scope_events.len;
    const parallel_threshold: usize = blk: {
        if (std.c.getenv("EZ_PARALLEL_SEM_THRESHOLD")) |v| {
            // parse decimal — fall through to default on any error
            var nv: usize = 0;
            var i: usize = 0;
            while (v[i] != 0 and v[i] >= '0' and v[i] <= '9') : (i += 1) {
                nv = nv * 10 + @as(usize, @intCast(v[i] - '0'));
            }
            if (nv > 0) break :blk nv;
        }
        break :blk 5000;
    };
    const parallel_sem = !env_disabled and ev_count >= parallel_threshold and !stream_sem_handled;

    if (parallel_sem) {
        const er_opts = event_resolver.Options{ .globals = globals };
        if (event_resolver.resolveFull(sem_arena_ptr.allocator(), &tree, tree.scope_events, er_opts)) |sem_result| {
            var sem = sem_result;
            type_refs.rebind(sem_arena_ptr.allocator(), &tree, &sem) catch return 0;
            semantic_mod.computeLoopBodyExitabilityPub(&tree, sem.loop_exit_reachable, sem.node_reachable);
            if (js_buffer.writeSemanticData(buf_ptr, &backing, &sem, @intCast(tree.nodes.len), tree.nodes.items(.tag), traversal.parents, 0, null, 0, null, null, null, null)) |off| {
                semantic_data_offset = off;
            } else |_| {}
            if (stash_for_types) {
                if (sem.parent_indices.len == 0) {
                    sem.parent_indices = parent_builder.buildParentsOnly(&tree, sem_arena_ptr.allocator()) catch &.{};
                }
                type_ffi.stashLastParse(&tree, &sem);
            }
        } else |_| {}
    } else if (!stream_sem_handled) {
        if (semantic_mod.SemanticAnalyzer.analyzeWithGlobals(sem_arena_ptr.allocator(), &tree, globals)) |sem_result| {
            var sem = sem_result;
            type_refs.rebind(sem_arena_ptr.allocator(), &tree, &sem) catch return 0;
            if (js_buffer.writeSemanticData(buf_ptr, &backing, &sem, @intCast(tree.nodes.len), tree.nodes.items(.tag), traversal.parents, 0, null, 0, null, null, null, null)) |off| {
                semantic_data_offset = off;
            } else |_| {}
            // Stash for facade parse-reuse. The checker reads semantic.parent_indices;
            // build them here (valid until the next parse reuses the sem arena).
            if (stash_for_types) {
                if (sem.parent_indices.len == 0) {
                    sem.parent_indices = parent_builder.buildParentsOnly(&tree, sem_arena_ptr.allocator()) catch &.{};
                }
                type_ffi.stashLastParse(&tree, &sem);
            }
        } else |_| {}
    }

    // Write comment positions into bump region (before UTF-16 conversion).
    // Comment positions are byte offsets that need the same UTF-16 conversion.
    const comment_count = lex_result.comment_count;
    var comment_starts_offset: u32 = 0;
    var comment_ends_offset: u32 = 0;
    var comment_kinds_offset: u32 = 0;
    var cs: []u32 = &.{};
    var ce: []u32 = &.{};
    if (comment_count > 0) {
        cs = try alloc.alloc(u32, comment_count);
        ce = try alloc.alloc(u32, comment_count);
        const ck = try alloc.alloc(u8, comment_count);
        @memcpy(cs, lex_result.comment_starts);
        @memcpy(ce, lex_result.comment_ends);
        @memcpy(ck, lex_result.comment_kinds);
        comment_starts_offset = js_buffer.ptrOffsetPub(buf_ptr, cs.ptr);
        comment_ends_offset = js_buffer.ptrOffsetPub(buf_ptr, ce.ptr);
        comment_kinds_offset = js_buffer.ptrOffsetPub(buf_ptr, ck.ptr);
    }

    // Compute token end positions (UTF-8 byte offsets).
    const tok_starts = tokens.items(.start);
    const tok_lens = tokens.items(.len);
    const tok_ends = try alloc.alloc(u32, tok_starts.len);
    for (tok_ends, tok_starts, tok_lens) |*te, ts, tl| te.* = ts + tl;
    const tok_ends_offset = if (tok_ends.len > 0) js_buffer.ptrOffsetPub(buf_ptr, tok_ends.ptr) else 0;
    // Publish tok_ends to trav_thread (it'll read after s_utf16_done acquire).
    if (use_stream_sem and stream_sem_thread != null) trav_tok_ends_slot = tok_ends;

    // es-parser v0.2.0+ drops lexer line_starts; build it in the bump buffer so
    // the offset math below (ptrOffsetPub) stays valid.
    const line_starts = try parser.span.computeLineStarts(alloc, source);
    const line_starts_offset = if (line_starts.len > 0) js_buffer.ptrOffsetPub(buf_ptr, line_starts.ptr) else 0;

    // Collect JSX position-override nodes (byte offsets) for UTF-16 conversion.
    // - jsx_gap_node: data.lhs = gap_start, data.rhs = gap_end (byte offsets)
    // - jsx_empty_expr: data.lhs = after '{', data.rhs = start of '}' (byte offsets)
    // - jsx_text_node with rhs != .none: rhs = leading_gap_start byte offset (start override only)
    //   End is already handled via tok_ends (lhs = last token index).
    const node_count: u32 = @intCast(tree.nodes.len);
    const node_tag_items = tree.nodes.items(.tag);
    const node_data_items = tree.nodes.items(.data);
    var gap_node_indices: []u32 = &.{};
    var gap_starts_u32: []u32 = &.{};
    var gap_ends_u32: []u32 = &.{};
    var text_gap_node_indices: []u32 = &.{};
    var text_gap_starts_u32: []u32 = &.{};
    // JSX nodes only exist in .jsx/.tsx files. For non-JSX languages (JS, TS),
    // skip the full-tree scan — saves ~1-2ms on a 1M-node file.
    if (language.isJsx()) {
        var gap_count: usize = 0;
        var text_gap_count: usize = 0;
        for (node_tag_items[0..node_count], node_data_items[0..node_count]) |nt, nd| {
            if (nt == .jsx_gap_node or nt == .jsx_empty_expr) gap_count += 1
            else if (nt == .jsx_text_node and nd.rhs != .none) text_gap_count += 1;
        }
        if (gap_count > 0) {
            gap_node_indices = try alloc.alloc(u32, gap_count);
            gap_starts_u32 = try alloc.alloc(u32, gap_count);
            gap_ends_u32 = try alloc.alloc(u32, gap_count);
            var gi: usize = 0;
            for (node_tag_items[0..node_count], node_data_items[0..node_count], 0..) |nt, nd, ni| {
                if (nt == .jsx_gap_node or nt == .jsx_empty_expr) {
                    gap_node_indices[gi] = @intCast(ni);
                    gap_starts_u32[gi] = nd.lhs.toInt();
                    gap_ends_u32[gi] = nd.rhs.toInt();
                    gi += 1;
                }
            }
        }
        if (text_gap_count > 0) {
            text_gap_node_indices = try alloc.alloc(u32, text_gap_count);
            text_gap_starts_u32 = try alloc.alloc(u32, text_gap_count);
            var tgi: usize = 0;
            for (node_tag_items[0..node_count], node_data_items[0..node_count], 0..) |nt, nd, ni| {
                if (nt == .jsx_text_node and nd.rhs != .none) {
                    text_gap_node_indices[tgi] = @intCast(ni);
                    text_gap_starts_u32[tgi] = nd.rhs.toInt();
                    tgi += 1;
                }
            }
        }
    }

    // v15: Per-node identifier name ranges (UTF-16 code-unit positions).
    // Filled POST-conversion using the already-converted tok_starts/tok_ends
    // (which are sorted and convert correctly). Pre-conversion pass only
    // records the '#' flag so we know to strip the leading '#' after.
    // node_name_starts/ends must NOT be in the spans array — they contain
    // 0-sentinels for non-identifier nodes interspersed with real values,
    // breaking the sorted-array assumption of convertMultiSpansToUtf16.
    const node_main_toks = tree.nodes.items(.main_token);
    var node_name_starts: []u32 = &.{};
    var node_name_ends:   []u32 = &.{};
    var node_name_starts_offset: u32 = 0;
    var node_name_ends_offset:   u32 = 0;
    if (node_count > 0) {
        node_name_starts = try alloc.alloc(u32, node_count);
        node_name_ends   = try alloc.alloc(u32, node_count);
        @memset(node_name_starts, 0);
        @memset(node_name_ends,   0);
        // Pre-pass: store private-identifier flag in node_name_starts.
        //   0 = not private
        //   1 = private, two-token ('#' token + name token, tok_lens[mt]==1)
        //   2 = private, single-token ('#name' as one token, tok_lens[mt]>1)
        // tok_starts/tok_lens are still byte-offset here so source[ts] is valid.
        for (0..node_count) |i| {
            const nt = node_tag_items[i];
            if (nt == .identifier or nt == .property_ident) {
                const mt = node_main_toks[i];
                const ts = tok_starts[mt];
                if (ts < source.len and source[ts] == '#') {
                    node_name_starts[i] = if (tok_lens[mt] == 1) 1 else 2;
                } else {
                    node_name_starts[i] = 0;
                }
            }
        }
        node_name_starts_offset = js_buffer.ptrOffsetPub(buf_ptr, node_name_starts.ptr);
        node_name_ends_offset   = js_buffer.ptrOffsetPub(buf_ptr, node_name_ends.ptr);
    }

    // Convert byte-offset arrays to UTF-16 in a single source scan.  tok_starts
    // is converted OUT-OF-PLACE into tok_starts_u16: the MultiArrayList token
    // starts stay BYTE so the type-checker reuse path (it indexes the byte
    // source for token text) reads correct positions, while the JS-facing
    // consumers below (node_name, tok_cmt_merge, node_pos / buildNodeSpans) use
    // the UTF-16 form.  For ASCII source byte == UTF-16, so tok_starts_u16
    // aliases tok_starts — no extra array, no conversion.  node_name_starts/ends
    // are intentionally excluded (see comment above).
    const src_ascii = js_buffer.isAllAscii(source);
    const tok_starts_u16: []u32 = if (src_ascii) tok_starts else try alloc.alloc(u32, tok_starts.len);
    const utf16_len = blk16: {
        if (src_ascii) break :blk16 @as(u32, @intCast(source.len));
        var srcs = [_][]u32{ tok_starts, tok_ends, cs, ce, line_starts, gap_starts_u32, gap_ends_u32, text_gap_starts_u32 };
        var dsts = [_][]u32{ tok_starts_u16, tok_ends, cs, ce, line_starts, gap_starts_u32, gap_ends_u32, text_gap_starts_u32 };
        break :blk16 js_buffer.convertMultiSpansToUtf16Out(source, &srcs, &dsts);
    };
    // After this: tok_starts_u16, tok_ends are UTF-16; tok_starts stays BYTE.
    // Post-pass: fill node_name_starts/ends from converted tok_starts/tok_ends.
    // node_name_starts[i] holds the private flag set pre-conversion:
    //   0 = not private, 1 = two-token private, 2 = single-token private.
    if (node_count > 0) {
        for (0..node_count) |i| {
            const nt = node_tag_items[i];
            if (nt == .identifier or nt == .property_ident) {
                const mt = node_main_toks[i];
                const flag = node_name_starts[i];
                if (flag == 0) {
                    node_name_starts[i] = tok_starts_u16[mt];
                    node_name_ends[i] = tok_ends[mt];
                } else if (flag == 1) {
                    // Two-token private: '#' tok + name tok (mt+1).
                    node_name_starts[i] = tok_starts_u16[mt] + 1;
                    node_name_ends[i] = if (mt + 1 < tok_starts.len) tok_ends[mt + 1] else tok_ends[mt];
                } else {
                    // Single-token private: '#name' all in mt.
                    node_name_starts[i] = tok_starts_u16[mt] + 1;
                    node_name_ends[i] = tok_ends[mt];
                }
            }
        }
    }

    // Signal trav_thread that tok_starts/tok_ends are now in UTF-16 — it will
    // run buildNodeSpans now (~3.2 ms) parallel with main's tok_cmt_merge +
    // writeCfgGraph + sem_join wait, removing node_spans from main's tail.
    // Hand it the UTF-16 token starts: buildNodeSpans needs UTF-16, but the
    // job was spawned with the byte MultiArrayList starts (preserved for reuse).
    // The release store below publishes this write to the trav thread's acquire
    // (it reads tok_starts only inside buildNodeSpans, after the acquire).
    if (use_stream_sem and stream_sem_thread != null) {
        trav_job.tok_starts = tok_starts_u16;
        s_utf16_done.store(true, .release);
    }

    // Build the token+comment merge order BEFORE joining the traversal thread.
    // The merge depends only on token starts and comment starts (parse outputs),
    // not on traversal data, so it overlaps with buildTraversal on trav_thread —
    // hides ~2 ms of merge cost behind the trav_join wait.
    //
    // Batched algorithm: comments are sparse (~35K vs 1.3M tokens on
    // typescript.js).  Per comment, binary-search the boundary in tok_starts
    // and SIMD-fill an identity run of token indices in between.
    const tok_cmt_merge_offset = blk: {
        const tok_count_u32: u32 = @intCast(tokens.len);
        const total = tokens.len + comment_count;
        if (total == 0) break :blk @as(u32, 0);
        const merged = try alloc.alloc(u32, total);
        var ti: u32 = 0;
        var mi: u32 = 0;
        const Vec4 = @Vector(4, u32);
        const step4: Vec4 = .{ 4, 4, 4, 4 };
        var ci: u32 = 0;
        while (ci < comment_count) : (ci += 1) {
            const c_start = cs[ci];
            // Binary-search the boundary in tok_starts_u16[ti..] where it > c_start.
            // c_start (cs) is UTF-16, so compare against the UTF-16 token starts.
            var lo: u32 = ti;
            var hi: u32 = tok_count_u32;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (tok_starts_u16[mid] <= c_start) lo = mid + 1 else hi = mid;
            }
            // SIMD-fill merged[mi..mi+(lo-ti)] with [ti, ti+1, ...].
            const run = lo - ti;
            var v: Vec4 = .{ ti, ti + 1, ti + 2, ti + 3 };
            var k: u32 = 0;
            while (k + 4 <= run) : (k += 4) {
                merged[mi + k ..][0..4].* = v;
                v += step4;
            }
            while (k < run) : (k += 1) merged[mi + k] = ti + k;
            mi += run;
            ti = lo;
            merged[mi] = tok_count_u32 + ci;
            mi += 1;
        }
        // Trailing token run (after last comment).
        const tail_run = tok_count_u32 - ti;
        var v: Vec4 = .{ ti, ti + 1, ti + 2, ti + 3 };
        var k: u32 = 0;
        while (k + 4 <= tail_run) : (k += 4) {
            merged[mi + k ..][0..4].* = v;
            v += step4;
        }
        while (k < tail_run) : (k += 1) merged[mi + k] = ti + k;
        break :blk js_buffer.ptrOffsetPub(buf_ptr, merged.ptr);
    };

    // ── Main-side writeCfgGraph (parallel with trav_thread / worker writeSem) ──
    // The worker spin-waits on s_cfg_done at the writeCfgGraph point inside
    // writeSemanticData and adopts our offset.  Hides the ~4 ms CFG cost off
    // the worker's tail.  Falls back to a worker-side compute if cpr is null
    // or the result is 0.
    if (use_stream_sem and stream_sem_thread != null) {
        // Wait for analyzer to publish sem_result.  Analyzer typically finishes
        // ~at parse_end (it's been streaming during parse), so by the time we
        // reach this line — after pre-fire + utf16 + tok_cmt (~6 ms post-parse)
        // — the wait is essentially zero.
        while (!s_analyzer_done.load(.acquire)) std.atomic.spinLoopHint();
        if (stream_sem_ctx.sem_result_ptr) |sr_ptr| {
            if (sr_ptr.code_path_result) |cpr| {
                if (js_buffer.writeCfgGraph(buf_ptr, alloc, &cpr, @intCast(tree.nodes.len), stream_parents_for_worker)) |off| {
                    stream_sem_ctx.main_cfg_graph_offset = off;
                } else |_| {}
            }
        }
        s_cfg_done.store(true, .release);
    }
    const t_pre_trav_join = if (trace_main) TraceTs.now() else undefined;

    // Join the traversal thread now — buildNodeSpans below needs it.
    if (trav_thread) |t| {
        t.join();
        live_trav_thread = null;
        if (trav_job.err) |e| return e;
        traversal = trav_job.result;
    }
    const t_post_trav_join = if (trace_main) TraceTs.now() else undefined;
    parent_indices_offset = js_buffer.ptrOffsetPub(buf_ptr, traversal.parents.ptr);
    pre_order_offset = js_buffer.ptrOffsetPub(buf_ptr, traversal.pre_order.ptr);
    post_order_offset = js_buffer.ptrOffsetPub(buf_ptr, traversal.post_order.ptr);
    dfs_events_offset = js_buffer.ptrOffsetPub(buf_ptr, @as([*]const u8, @ptrCast(traversal.dfs_events.ptr)));
    resolved_parent_offset = if (traversal.resolved_parents.len > 0)
        js_buffer.ptrOffsetPub(buf_ptr, traversal.resolved_parents.ptr) else 0;
    type_overrides_offset = if (traversal.type_overrides.len > 0)
        js_buffer.ptrOffsetPub(buf_ptr, traversal.type_overrides.ptr) else 0;
    parent_kind_offset = if (traversal.parent_kinds.len > 0)
        js_buffer.ptrOffsetPub(buf_ptr, traversal.parent_kinds.ptr) else 0;

    // Compute node start/end positions (UTF-16). When streaming-sem is on,
    // trav_thread already ran buildNodeSpans after s_utf16_done — adopt its
    // result.  Otherwise (sequential / parallel-cfg paths) compute here on main.
    const node_pos = if (trav_job.node_pos) |np| np else try js_buffer.buildNodeSpans(
        alloc,
        tree.nodes.items(.tag),
        tokens.items(.tag),
        tok_starts_u16,
        tok_ends,
        traversal.pre_order,
        tree.node_end_toks,
        traversal.min_tok,
        node_count,
        source,
    );
    const t_node_spans_end = if (trace_main) TraceTs.now() else undefined;

    // Override positions for jsx_gap_node and jsx_text_node.  Skip the full
    // node-tag scan for non-JSX languages — they can't have JSX nodes.
    var needs_resort = false;
    if (language.isJsx()) {
        for (0..node_count) |i| {
            const nt = node_tag_items[i];
            const nd = node_data_items[i];
            if (nt == .jsx_text_node) {
                node_pos.ends[i] = tok_starts_u16[nd.lhs.toInt()];
                needs_resort = true;
            }
        }
        if (gap_node_indices.len > 0) {
            for (gap_node_indices, gap_starts_u32, gap_ends_u32) |ni, gs, ge| {
                node_pos.starts[ni] = gs;
                node_pos.ends[ni] = ge;
            }
            needs_resort = true;
        }
        if (text_gap_node_indices.len > 0) {
            for (text_gap_node_indices, text_gap_starts_u32) |ni, gs| {
                node_pos.starts[ni] = gs;
            }
            needs_resort = true;
        }
    }
    if (needs_resort) {
        // Re-sort sorted_by_start after position overrides.
        const GapSortCtx = struct {
            starts: []const u32,
            ends: []const u32,
            pub fn lessThan(ctx: @This(), a: u32, b: u32) bool {
                const sa = ctx.starts[a]; const sb = ctx.starts[b];
                if (sa != sb) return sa < sb;
                return (ctx.ends[a] -| sa) < (ctx.ends[b] -| sb);
            }
        };
        std.mem.sortUnstable(u32, node_pos.sorted_by_start, GapSortCtx{
            .starts = node_pos.starts, .ends = node_pos.ends,
        }, GapSortCtx.lessThan);
    }

    const node_start_pos_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.starts.ptr) else 0;
    const node_end_pos_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.ends.ptr) else 0;
    const max_tok_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.max_tok.ptr) else 0;
    const min_tok_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.min_tok.ptr) else 0;
    const sorted_by_start_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.sorted_by_start.ptr) else 0;

    const t_tok_cmt_end = if (trace_main) TraceTs.now() else undefined;

    const parse_errors = try js_buffer.copyParseErrors(alloc, buf_ptr, &tree);

    // Write the header at offset 0.
    js_buffer.writeHeader(buf_ptr, &tree, .{
        .source_start = if (bom.has_bom) source_start + 3 else source_start,
        .source_len = @intCast(source.len),
        .source_utf16_len = utf16_len,
        .total_used = backing.bytesUsed(),
        .flags = if (bom.has_bom) js_buffer.FLAG_HAS_BOM else 0,
        .parent_indices_offset = parent_indices_offset,
        .semantic_data_offset = semantic_data_offset,
        .pre_order_offset = pre_order_offset,
        .post_order_offset = post_order_offset,
        .dfs_events_offset = dfs_events_offset,
        .source_type = if (parse_options.is_module) 1 else 0,
        .comment_count = comment_count,
        .comment_starts_offset = comment_starts_offset,
        .comment_ends_offset = comment_ends_offset,
        .comment_kinds_offset = comment_kinds_offset,
        .tok_ends_offset = tok_ends_offset,
        // JS reads token starts (_tokStarts) from here.  tree.tokens.items(.start)
        // is kept BYTE for type-checker reuse; point JS at the UTF-16 array.
        .tok_starts_offset = if (tokens.len > 0) js_buffer.ptrOffsetPub(buf_ptr, tok_starts_u16.ptr) else 0,
        .node_start_pos_offset = node_start_pos_offset,
        .node_end_pos_offset = node_end_pos_offset,
        .line_starts_offset = line_starts_offset,
        .line_starts_count = @intCast(line_starts.len),
        .max_tok_offset = max_tok_offset,
        .min_tok_offset = min_tok_offset,
        .sorted_by_start_offset = sorted_by_start_offset,
        .tok_cmt_merge_offset = tok_cmt_merge_offset,
        .resolved_parent_offset = resolved_parent_offset,
        .type_overrides_offset = type_overrides_offset,
        .parent_kind_offset = parent_kind_offset,
        .node_name_starts_offset = node_name_starts_offset,
        .node_name_ends_offset = node_name_ends_offset,
        .parse_errors = parse_errors,
    });

    const t_header_end = if (trace_main) TraceTs.now() else undefined;
    // Streaming-sem path: spin on `analyzer_done`, run writeCfgGraph on main
    // in parallel with the worker's other writeSem phases. After both done,
    // patch the cfg_graph_offset and semantic_data_offset header fields.
    if (use_stream_sem and stream_sem_thread != null and stream_sem_handled) {
        if (stream_sem_thread) |th| th.join();
        live_sem_thread = null;
        const t_sem_join_end = if (trace_main) TraceTs.now() else undefined;
        if (trace_main) {
            std.debug.print(
                "[main] lex={d:.2} parse={d:.2} parents_only={d:.2} depths={d:.2} tag_csr={d:.2} | utf16+misc={d:.2} trav_join={d:.2} node_spans={d:.2} tok_cmt={d:.2} header={d:.2} sem_join={d:.2} | total={d:.2}\n",
                .{
                    TraceTs.ms(t_start, t_lex_end),
                    TraceTs.ms(t_lex_end, t_parse_end),
                    TraceTs.ms(t_parse_end, t_parents_only_end),
                    TraceTs.ms(t_parents_only_end, t_depths_end),
                    TraceTs.ms(t_depths_end, t_tag_csr_end),
                    TraceTs.ms(t_parents_ready, t_pre_trav_join),
                    TraceTs.ms(t_pre_trav_join, t_post_trav_join),
                    TraceTs.ms(t_post_trav_join, t_node_spans_end),
                    TraceTs.ms(t_node_spans_end, t_tok_cmt_end),
                    TraceTs.ms(t_tok_cmt_end, t_header_end),
                    TraceTs.ms(t_header_end, t_sem_join_end),
                    TraceTs.ms(t_start, t_sem_join_end),
                },
            );
        }
        if (stream_sem_ctx.err == null and stream_sem_ctx.semantic_data_offset != 0) {
            const real_off = stream_sem_ctx.semantic_data_offset;
            const sd_off_addr: *u32 = @ptrCast(@alignCast(buf_ptr + js_buffer.semanticDataOffsetFieldOff()));
            sd_off_addr.* = real_off;
            // Stash the streamed parse for facade reuse (kills the double-parse
            // for >=100KB files too). Worker used `stream_parents_for_worker`.
            if (stash_for_types and stream_sem_ctx.sem_value != null) {
                var sv = stream_sem_ctx.sem_value.?;
                if (sv.parent_indices.len == 0) sv.parent_indices = stream_parents_for_worker;
                type_ffi.stashLastParse(&tree, &sv);
            }
            const main_end = backing.bytesUsed();
            const worker_end = worker_backing.endOffset();
            tl_last_bump_need = streamedBumpNeed(backing.inner.end_index, worker_backing.inner.end_index);
            return if (worker_end > main_end) worker_end else main_end;
        }
        // The worker failed or produced nothing, but the main partition is
        // still only 3/4 of the bump.
        tl_last_bump_need = streamedBumpNeed(backing.inner.end_index, 0);
        return backing.bytesUsed();
    }
    tl_last_bump_need = backing.inner.end_index;
    return backing.bytesUsed();
}

/// Bump bytes (buffer size minus header and source) the last successful
/// parseImpl / parseAndLintImpl on this thread needed. Read by measureNeed.
threadlocal var tl_last_bump_need: usize = 0;

/// Bump size that gives the main partition (3/4) `main_used` bytes and the
/// sem worker partition (1/4) `worker_used` bytes; see bump_split.
fn streamedBumpNeed(main_used: usize, worker_used: usize) usize {
    const for_main = (main_used * 4 + 2) / 3;
    const for_worker = worker_used * 4;
    return @max(for_main, for_worker);
}

// ── parseAndLint C ABI ───────────────────────────────────────────
//
// Single call that runs the full pipeline ONCE and produces both:
//   (a) the compact JS AST buffer  (same format as ez_parse)
//   (b) native lint diagnostics    (same format as ez_lint)
//
// Avoids double lex+parse+semantic: the live AST and SemanticResult are
// reused for lint before being serialized into the JS buffer format.
//
// Layout:
//   buf[0..return_value)  → AST buffer (same as ez_parse output)
//   out_ptr[0..N)         → diagnostics (same as ez_lint output)
//
// Returns bytes used in buf (same as ez_parse), or 0 on error.
// On error out_ptr is undefined; on success out_ptr[0..4] holds diag count.

pub export fn ez_parse_and_lint(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    lang_val: u8,
    out_ptr: [*]u8,
    out_len: u32,
) u32 {
    return parseAndLintImpl(buf_ptr, buf_len, source_start, source_len, parseOptionsFromLang(lang_val), false, &.{}, out_ptr, out_len, null) catch 0;
}

fn parseAndLintImpl(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    parse_options: parser_mod.Parser.ParseOptions,
    lint_on_parse_error: bool,
    globals: []const u8,
    out_ptr: [*]u8,
    out_len: u32,
    config: ?*const linter_root.config.Config,
) !u32 {
    if (source_start + source_len > buf_len) return 0;
    if (source_start < js_buffer.HEADER_SIZE) return 0;

    const raw_source = buf_ptr[source_start .. source_start + source_len];
    const bom = js_buffer.stripBom(raw_source);
    const source = bom.text;
    const language = parse_options.language;

    var backing = js_buffer.JsBufferAllocator.init(buf_ptr, source_start);
    const alloc = backing.allocator();

    const lex_result = tokenizeMaybeFused(alloc, source, language) catch |e| return e;
    var lex_tokens = lex_result.tokens;
    var tree = parser_mod.Parser.parseWithOptions(alloc, source, lex_tokens.slice(), parse_options) catch |e| return e;
    const tokens = tree.tokens;
    const parse_errors = try js_buffer.copyParseErrors(alloc, buf_ptr, &tree);

    const traversal = traversal_builder.buildTraversal(&tree, alloc) catch |e| return e;
    const parent_indices_offset = js_buffer.ptrOffsetPub(buf_ptr, traversal.parents.ptr);
    const pre_order_offset      = js_buffer.ptrOffsetPub(buf_ptr, traversal.pre_order.ptr);
    const post_order_offset     = js_buffer.ptrOffsetPub(buf_ptr, traversal.post_order.ptr);
    const dfs_events_offset     = js_buffer.ptrOffsetPub(buf_ptr, @as([*]const u8, @ptrCast(traversal.dfs_events.ptr)));
    const resolved_parent_offset = if (traversal.resolved_parents.len > 0)
        js_buffer.ptrOffsetPub(buf_ptr, traversal.resolved_parents.ptr) else 0;
    const type_overrides_offset = if (traversal.type_overrides.len > 0)
        js_buffer.ptrOffsetPub(buf_ptr, traversal.type_overrides.ptr) else 0;
    const parent_kind_offset = if (traversal.parent_kinds.len > 0)
        js_buffer.ptrOffsetPub(buf_ptr, traversal.parent_kinds.ptr) else 0;

    // Semantic analysis — keep result alive for lint below.
    var semantic_data_offset: u32 = 0;
    var sem_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer sem_arena.deinit();
    var sem_result_opt: ?semantic_mod.SemanticResult = null;
    if (semantic_mod.SemanticAnalyzer.analyzeWithOptions(sem_arena.allocator(), &tree, .{
        .is_module = parse_options.is_module,
        .globals = globals,
        .build_parents = true,
    })) |sr| {
        sem_result_opt = sr;
        type_refs.rebind(sem_arena.allocator(), &tree, &sem_result_opt.?) catch return 0;
        if (js_buffer.writeSemanticData(buf_ptr, &backing, &sem_result_opt.?, @intCast(tree.nodes.len), tree.nodes.items(.tag), traversal.parents, 0, null, 0, null, null, null, null)) |off| {
            semantic_data_offset = off;
        } else |_| {}
    } else |_| {}

    // ── Run lint (while AST + SemanticResult are still live, UTF-8 offsets intact) ──
    //
    // This is the key: we reuse the already-computed tree and sem_result rather
    // than re-parsing.  Lint MUST happen before the UTF-16 conversion below.
    const lint_arena_impl = getLintArena();
    defer _ = lint_arena_impl.reset(.retain_capacity);
    const lint_arena = lint_arena_impl.allocator();

    var empty_sem = semantic_mod.SemanticResult.initEmpty(lint_arena);
    const sem_ptr: *const semantic_mod.SemanticResult =
        if (sem_result_opt != null) &sem_result_opt.? else &empty_sem;

    // A file that doesn't parse gets no rule diagnostics: rules would only
    // report noise on the recovered AST. JS reports the parse error instead.
    var raw_diagnostics: []const linter_root.LintDiagnostic = &.{};
    if (parse_errors.count == 0 or lint_on_parse_error) {
        raw_diagnostics = linter_mod.lint(lint_arena, &tree, sem_ptr, config, language) catch &.{};
    }
    const diagnostics = filterDiagsByDisables(lint_arena, raw_diagnostics, source) catch raw_diagnostics;

    // Serialize diagnostics into out_ptr (same format as ez_lint).
    if (out_len >= 4) {
        const out = out_ptr[0..out_len];
        // The count is of the diagnostics that fit: JS reads exactly that
        // many and has no end offset to stop at (the return value is the AST
        // size).
        var pos: u32 = 4;
        var written: u32 = 0;
        for (diagnostics) |diag| {
            const w = serializeDiag(out, pos, diag) orelse break;
            pos = w;
            written += 1;
        }
        std.mem.writeInt(u32, out[0..4], written, .little);
    }

    // Write comment positions (before UTF-16 conversion).
    const comment_count = lex_result.comment_count;
    var comment_starts_offset: u32 = 0;
    var comment_ends_offset:   u32 = 0;
    var comment_kinds_offset:  u32 = 0;
    var cs2: []u32 = &.{};
    var ce2: []u32 = &.{};
    if (comment_count > 0) {
        cs2 = try alloc.alloc(u32, comment_count);
        ce2 = try alloc.alloc(u32, comment_count);
        const ck = try alloc.alloc(u8, comment_count);
        @memcpy(cs2, lex_result.comment_starts);
        @memcpy(ce2, lex_result.comment_ends);
        @memcpy(ck, lex_result.comment_kinds);
        comment_starts_offset = js_buffer.ptrOffsetPub(buf_ptr, cs2.ptr);
        comment_ends_offset   = js_buffer.ptrOffsetPub(buf_ptr, ce2.ptr);
        comment_kinds_offset  = js_buffer.ptrOffsetPub(buf_ptr, ck.ptr);
    }

    const tok_starts = tokens.items(.start);
    const tok_lens = tokens.items(.len);
    const tok_ends = try alloc.alloc(u32, tok_starts.len);
    for (tok_ends, tok_starts, tok_lens) |*te, ts, tl| te.* = ts + tl;
    const tok_ends_offset = if (tok_ends.len > 0) js_buffer.ptrOffsetPub(buf_ptr, tok_ends.ptr) else 0;

    // es-parser v0.2.0+ drops lexer line_starts; build it in the bump buffer.
    const line_starts = try parser.span.computeLineStarts(alloc, source);
    const line_starts_offset = if (line_starts.len > 0) js_buffer.ptrOffsetPub(buf_ptr, line_starts.ptr) else 0;

    // Collect JSX position-override nodes for UTF-16 conversion (see parseImpl for details).
    const node_count: u32 = @intCast(tree.nodes.len);
    const node_tag_items2 = tree.nodes.items(.tag);
    const node_data_items2 = tree.nodes.items(.data);
    var gap_node_indices2: []u32 = &.{};
    var gap_starts_u322: []u32 = &.{};
    var gap_ends_u322: []u32 = &.{};
    var text_gap_node_indices2: []u32 = &.{};
    var text_gap_starts_u322: []u32 = &.{};
    {
        var gap_count: usize = 0;
        var text_gap_count: usize = 0;
        for (node_tag_items2[0..node_count], node_data_items2[0..node_count]) |nt, nd| {
            if (nt == .jsx_gap_node or nt == .jsx_empty_expr) gap_count += 1
            else if (nt == .jsx_text_node and nd.rhs != .none) text_gap_count += 1;
        }
        if (gap_count > 0) {
            gap_node_indices2 = try alloc.alloc(u32, gap_count);
            gap_starts_u322 = try alloc.alloc(u32, gap_count);
            gap_ends_u322 = try alloc.alloc(u32, gap_count);
            var gi: usize = 0;
            for (node_tag_items2[0..node_count], node_data_items2[0..node_count], 0..) |nt, nd, ni| {
                if (nt == .jsx_gap_node or nt == .jsx_empty_expr) {
                    gap_node_indices2[gi] = @intCast(ni);
                    gap_starts_u322[gi] = nd.lhs.toInt();
                    gap_ends_u322[gi] = nd.rhs.toInt();
                    gi += 1;
                }
            }
        }
        if (text_gap_count > 0) {
            text_gap_node_indices2 = try alloc.alloc(u32, text_gap_count);
            text_gap_starts_u322 = try alloc.alloc(u32, text_gap_count);
            var tgi: usize = 0;
            for (node_tag_items2[0..node_count], node_data_items2[0..node_count], 0..) |nt, nd, ni| {
                if (nt == .jsx_text_node and nd.rhs != .none) {
                    text_gap_node_indices2[tgi] = @intCast(ni);
                    text_gap_starts_u322[tgi] = nd.rhs.toInt();
                    tgi += 1;
                }
            }
        }
    }

    // v15: Per-node identifier name ranges — same fix as parseImpl.
    // Pre-pass stores '#' flag; post-conversion fills from converted tok_starts/tok_ends.
    const node_main_toks2 = tree.nodes.items(.main_token);
    var node_name_starts2: []u32 = &.{};
    var node_name_ends2:   []u32 = &.{};
    var node_name_starts_offset2: u32 = 0;
    var node_name_ends_offset2:   u32 = 0;
    if (node_count > 0) {
        node_name_starts2 = try alloc.alloc(u32, node_count);
        node_name_ends2   = try alloc.alloc(u32, node_count);
        @memset(node_name_starts2, 0);
        @memset(node_name_ends2,   0);
        // Pre-pass: 0=not private, 1=two-token private, 2=single-token private.
        for (0..node_count) |i| {
            const nt = node_tag_items2[i];
            if (nt == .identifier or nt == .property_ident) {
                const mt = node_main_toks2[i];
                const ts = tok_starts[mt];
                if (ts < source.len and source[ts] == '#') {
                    node_name_starts2[i] = if (tok_lens[mt] == 1) 1 else 2;
                } else {
                    node_name_starts2[i] = 0;
                }
            }
        }
        node_name_starts_offset2 = js_buffer.ptrOffsetPub(buf_ptr, node_name_starts2.ptr);
        node_name_ends_offset2   = js_buffer.ptrOffsetPub(buf_ptr, node_name_ends2.ptr);
    }

    // Single-pass UTF-16 conversion (node_name_starts2/ends2 excluded — unsorted sentinels).
    var spans2 = [_][]u32{ tok_starts, tok_ends, cs2, ce2, line_starts, gap_starts_u322, gap_ends_u322, text_gap_starts_u322 };
    const utf16_len = js_buffer.convertMultiSpansToUtf16(source, &spans2);

    // Post-pass: fill node_name_starts2/ends2 from now-UTF-16 tok_starts/tok_ends.
    // Flag: 0=not private, 1=two-token private, 2=single-token private.
    if (node_count > 0) {
        for (0..node_count) |i| {
            const nt = node_tag_items2[i];
            if (nt == .identifier or nt == .property_ident) {
                const mt = node_main_toks2[i];
                const flag = node_name_starts2[i];
                if (flag == 0) {
                    node_name_starts2[i] = tok_starts[mt];
                    node_name_ends2[i] = tok_ends[mt];
                } else if (flag == 1) {
                    node_name_starts2[i] = tok_starts[mt] + 1;
                    node_name_ends2[i] = if (mt + 1 < tok_starts.len) tok_ends[mt + 1] else tok_ends[mt];
                } else {
                    node_name_starts2[i] = tok_starts[mt] + 1;
                    node_name_ends2[i] = tok_ends[mt];
                }
            }
        }
    }

    const node_pos = try js_buffer.buildNodeSpans(
        alloc,
        tree.nodes.items(.tag),
        tokens.items(.tag),
        tok_starts,
        tok_ends,
        traversal.pre_order,
        tree.node_end_toks,
        traversal.min_tok,
        node_count,
        source,
    );

    // Override positions for jsx_gap_node and jsx_text_node.
    var needs_resort2 = false;
    for (0..node_count) |i| {
        const nt = node_tag_items2[i];
        const nd = node_data_items2[i];
        if (nt == .jsx_text_node) {
            node_pos.ends[i] = tok_starts[nd.lhs.toInt()];
            needs_resort2 = true;
        }
    }
    if (gap_node_indices2.len > 0) {
        for (gap_node_indices2, gap_starts_u322, gap_ends_u322) |ni, gs, ge| {
            node_pos.starts[ni] = gs;
            node_pos.ends[ni] = ge;
        }
        needs_resort2 = true;
    }
    if (text_gap_node_indices2.len > 0) {
        for (text_gap_node_indices2, text_gap_starts_u322) |ni, gs| {
            node_pos.starts[ni] = gs;
        }
        needs_resort2 = true;
    }
    if (needs_resort2) {
        const GapSortCtx2 = struct {
            starts: []const u32,
            ends: []const u32,
            pub fn lessThan(ctx: @This(), a: u32, b: u32) bool {
                const sa = ctx.starts[a]; const sb = ctx.starts[b];
                if (sa != sb) return sa < sb;
                return (ctx.ends[a] -| sa) < (ctx.ends[b] -| sb);
            }
        };
        std.mem.sortUnstable(u32, node_pos.sorted_by_start, GapSortCtx2{
            .starts = node_pos.starts, .ends = node_pos.ends,
        }, GapSortCtx2.lessThan);
    }

    const node_start_pos_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.starts.ptr) else 0;
    const node_end_pos_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.ends.ptr) else 0;
    const max_tok_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.max_tok.ptr) else 0;
    const min_tok_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.min_tok.ptr) else 0;
    const sorted_by_start_offset = if (node_count > 0) js_buffer.ptrOffsetPub(buf_ptr, node_pos.sorted_by_start.ptr) else 0;

    // Merged token + comment order (see parseImpl for format).
    const tok_cmt_merge_offset = blk: {
        const total = tokens.len + comment_count;
        if (total == 0) break :blk @as(u32, 0);
        const merged = try alloc.alloc(u32, total);
        var ti: u32 = 0;
        var ci: u32 = 0;
        var mi: u32 = 0;
        while (ti < tokens.len and ci < comment_count) {
            if (tok_starts[ti] <= cs2[ci]) {
                merged[mi] = ti;
                ti += 1;
            } else {
                merged[mi] = @as(u32, @intCast(tokens.len)) + ci;
                ci += 1;
            }
            mi += 1;
        }
        while (ti < tokens.len) : ({ ti += 1; mi += 1; }) merged[mi] = ti;
        while (ci < comment_count) : ({ ci += 1; mi += 1; }) merged[mi] = @as(u32, @intCast(tokens.len)) + ci;
        break :blk js_buffer.ptrOffsetPub(buf_ptr, merged.ptr);
    };

    js_buffer.writeHeader(buf_ptr, &tree, .{
        .source_start        = if (bom.has_bom) source_start + 3 else source_start,
        .source_len          = @intCast(source.len),
        .source_utf16_len    = utf16_len,
        .total_used          = backing.bytesUsed(),
        .flags               = if (bom.has_bom) js_buffer.FLAG_HAS_BOM else 0,
        .parent_indices_offset  = parent_indices_offset,
        .semantic_data_offset   = semantic_data_offset,
        .pre_order_offset       = pre_order_offset,
        .post_order_offset      = post_order_offset,
        .dfs_events_offset      = dfs_events_offset,
        .source_type            = if (parse_options.is_module) 1 else 0,
        .comment_count          = comment_count,
        .comment_starts_offset  = comment_starts_offset,
        .comment_ends_offset    = comment_ends_offset,
        .comment_kinds_offset   = comment_kinds_offset,
        .tok_ends_offset        = tok_ends_offset,
        .node_start_pos_offset  = node_start_pos_offset,
        .node_end_pos_offset    = node_end_pos_offset,
        .line_starts_offset     = line_starts_offset,
        .line_starts_count      = @intCast(line_starts.len),
        .max_tok_offset         = max_tok_offset,
        .min_tok_offset         = min_tok_offset,
        .sorted_by_start_offset = sorted_by_start_offset,
        .tok_cmt_merge_offset   = tok_cmt_merge_offset,
        .resolved_parent_offset = resolved_parent_offset,
        .type_overrides_offset  = type_overrides_offset,
        .parent_kind_offset     = parent_kind_offset,
        .node_name_starts_offset = node_name_starts_offset2,
        .node_name_ends_offset   = node_name_ends_offset2,
        .parse_errors            = parse_errors,
    });

    tl_last_bump_need = backing.inner.end_index;
    return backing.bytesUsed();
}

// ez_tag_count and ez_tag_name are exported from layout.zig.


// ── Lint C ABI ───────────────────────────────────────────────────
//
// Run the full lint pipeline (lex → parse → semantic → lint) on
// source bytes already placed in the caller's buffer and write
// diagnostics to a separate output buffer.
//
// Output format (little-endian):
//   [u32: count]
//   per diagnostic:
//     [u32: span_start]   byte offset into source
//     [u8:  severity]     0 = error, 1 = warning
//     [u8:  rule_len]
//     [rule_len bytes]
//     [u16: msg_len]
//     [msg_len bytes]
//
// Returns bytes written to out_ptr, or 0 on error / buffer too small.

pub export fn ez_lint(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    lang_val: u8,
    out_ptr: [*]u8,
    out_len: u32,
) u32 {
    return lintImpl(buf_ptr, buf_len, source_start, source_len, lang_val, out_ptr, out_len, null, "") catch 0;
}

/// Same as ez_lint but accepts an absolute file path, enabling cross-module
/// type resolution via ModuleCache.  path_ptr/path_len encode a UTF-8 string
/// (no null terminator required).
pub export fn ez_lint_with_path(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    lang_val: u8,
    out_ptr: [*]u8,
    out_len: u32,
    path_ptr: [*]const u8,
    path_len: u32,
) u32 {
    const file_path = path_ptr[0..path_len];
    return lintImpl(buf_ptr, buf_len, source_start, source_len, lang_val, out_ptr, out_len, null, file_path) catch 0;
}

/// Build a null-separated `name\0name\0…` buffer from the default ES
/// builtin global list.  event_resolver pre-declares each as an
/// implicit_global symbol so references resolve cleanly.
fn buildGlobalsBytes(
    arena: std.mem.Allocator,
    inline_globals: []const linter_root.lint_context.InlineGlobalEntry,
    config: ?*const linter_root.config.Config,
) ![]u8 {
    // Pre-declare: (a) ES builtin readonly globals (Object, Array, ...),
    // (b) CommonJS globals (require/module/exports) when sourceType is
    // commonjs, (c) inline `/* global X */` directives, (d) config-supplied
    // `languageOptions.globals` keys.  Symbol-phase rules tolerate
    // resolution to implicit_global symbols (codegen handles via
    // isImplicitGlobal check) so pre-declaring doesn't make existing
    // rules silently stop firing.
    const is_commonjs = blk: {
        if (config) |cfg| if (cfg.language_options) |lo| if (lo.* == .object) {
            // sourceType lives in either languageOptions.sourceType OR
            // languageOptions.parserOptions.sourceType — check both.
            if (lo.object.get("sourceType")) |st| if (st == .string) {
                if (std.mem.eql(u8, st.string, "commonjs")) break :blk true;
            };
            if (lo.object.get("parserOptions")) |po| if (po == .object) {
                if (po.object.get("sourceType")) |st| if (st == .string) {
                    if (std.mem.eql(u8, st.string, "commonjs")) break :blk true;
                };
            };
        };
        break :blk false;
    };
    // Only include ES2015+ / ES2020+ globals based on ecmaVersion in languageOptions.
    // When ecmaVersion is explicitly < 2015, ES2015+ globals (Map, Set, Symbol, etc.)
    // are not in the environment.  When ecmaVersion is 2015–2019, globalThis is not
    // available (it was introduced in ES2020).  Default (unspecified) = include all.
    const ecmaVersionInt = blk: {
        if (config) |cfg| if (cfg.language_options) |lo| if (lo.* == .object) {
            if (lo.object.get("ecmaVersion")) |ev| {
                if (ev == .integer) break :blk ev.integer;
            }
        };
        break :blk @as(i64, 0); // 0 = unspecified → include all
    };
    // ecmaVersion is expressed as either a year (2015–2030+) or a short number (3–16).
    // Year 2015 = short 6, year 2020 = short 11.
    // When 0 (unspecified), include everything.
    const is_year_form = ecmaVersionInt >= 2015;
    const include_es2015 = ecmaVersionInt == 0 or
        (is_year_form and ecmaVersionInt >= 2015) or
        (!is_year_form and ecmaVersionInt >= 6);
    const include_es2020 = ecmaVersionInt == 0 or
        (is_year_form and ecmaVersionInt >= 2020) or
        (!is_year_form and ecmaVersionInt >= 11);
    var total: usize = 0;
    for (linter_root.lint_context.BUILTIN_ES5_GLOBALS) |g| total += g.len + 1;
    if (include_es2015) {
        for (linter_root.lint_context.BUILTIN_ES2015_GLOBALS) |g| total += g.len + 1;
    }
    if (include_es2020) {
        for (linter_root.lint_context.BUILTIN_ES2020_GLOBALS) |g| total += g.len + 1;
    }
    if (is_commonjs) {
        for (linter_root.lint_context.COMMONJS_READONLY_GLOBALS) |g| total += g.len + 1;
    }
    for (inline_globals) |ig| {
        if (!ig.is_off) total += ig.name.len + 1;
    }
    if (config) |cfg| if (cfg.language_options) |lo| if (lo.* == .object) {
        if (lo.object.get("globals")) |gv| if (gv == .object) {
            var it = gv.object.iterator();
            while (it.next()) |kv| {
                const v = kv.value_ptr.*;
                if (v == .string and std.mem.eql(u8, v.string, "off")) continue;
                total += kv.key_ptr.*.len + 1;
            }
        };
    };
    const buf = try arena.alloc(u8, total);
    var pos: usize = 0;
    for (linter_root.lint_context.BUILTIN_ES5_GLOBALS) |g| {
        @memcpy(buf[pos..pos + g.len], g);
        pos += g.len;
        buf[pos] = 0;
        pos += 1;
    }
    if (include_es2015) {
        for (linter_root.lint_context.BUILTIN_ES2015_GLOBALS) |g| {
            @memcpy(buf[pos..pos + g.len], g);
            pos += g.len;
            buf[pos] = 0;
            pos += 1;
        }
    }
    if (include_es2020) {
        for (linter_root.lint_context.BUILTIN_ES2020_GLOBALS) |g| {
            @memcpy(buf[pos..pos + g.len], g);
            pos += g.len;
            buf[pos] = 0;
            pos += 1;
        }
    }
    if (is_commonjs) {
        for (linter_root.lint_context.COMMONJS_READONLY_GLOBALS) |g| {
            @memcpy(buf[pos..pos + g.len], g);
            pos += g.len;
            buf[pos] = 0;
            pos += 1;
        }
    }
    for (inline_globals) |ig| {
        if (ig.is_off) continue;
        @memcpy(buf[pos..pos + ig.name.len], ig.name);
        pos += ig.name.len;
        buf[pos] = 0;
        pos += 1;
    }
    if (config) |cfg| if (cfg.language_options) |lo| if (lo.* == .object) {
        if (lo.object.get("globals")) |gv| if (gv == .object) {
            var it = gv.object.iterator();
            while (it.next()) |kv| {
                const v = kv.value_ptr.*;
                if (v == .string and std.mem.eql(u8, v.string, "off")) continue;
                const k = kv.key_ptr.*;
                @memcpy(buf[pos..pos + k.len], k);
                pos += k.len;
                buf[pos] = 0;
                pos += 1;
            }
        };
    };
    return buf;
}

fn lintImpl(
    buf_ptr: [*]u8,
    buf_len: u32,
    source_start: u32,
    source_len: u32,
    lang_val: u32,
    out_ptr: [*]u8,
    out_len: u32,
    config: ?*const linter_root.config.Config,
    file_path: []const u8,
) !u32 {
    if (source_start + source_len > buf_len) return 0;
    if (source_start < js_buffer.HEADER_SIZE) return 0;

    const raw_source = buf_ptr[source_start .. source_start + source_len];
    const bom = js_buffer.stripBom(raw_source);
    const source = bom.text;
    // lang_val packs the source type like napi.parse / parseAndLint (see
    // langOf). Without the module bit, top-level await / for-await / await
    // using fail to parse as await_expr and rules like await-thenable miss
    // the diagnostics; without globalReturn, CommonJS top-level `return`
    // doesn't parse.
    const parse_options = parseOptionsFromLang(lang_val);
    const language = parse_options.language;

    // Bump allocator over the AST buffer for parse data.
    var backing = js_buffer.JsBufferAllocator.init(buf_ptr, source_start);
    const bump = backing.allocator();

    const lex_result = try tokenizeMaybeFused(bump, source, language);
    var tokens = lex_result.tokens;
    var tree = try parser_mod.Parser.parseWithOptions(bump, source, tokens.slice(), parse_options);

    // Pooled thread-local arena — reset after use, never freed between calls.
    const arena_impl = getLintArena();
    defer _ = arena_impl.reset(.retain_capacity);
    const arena = arena_impl.allocator();

    // Build a null-separated globals buffer so the semantic analyzer can
    // pre-declare ES builtins (Object, isNaN, ...) AND any names listed
    // in inline `/* global X */` directives as implicit_global symbols.
    // Without this every ref to Object / declared-global is unresolved and
    // rules like no-undef fire false positives.
    const inline_globals = @import("../linter/lint_context.zig").scanInlineGlobals(arena, source) catch &[_]@import("../linter/lint_context.zig").InlineGlobalEntry{};
    const globals_bytes = buildGlobalsBytes(arena, inline_globals, config) catch &[_]u8{};

    var sem_result = if (linter_mod.needsSemantic(config))
        try semantic_mod.SemanticAnalyzer.analyzeWithOptions(arena, &tree, .{
            .build_parents = true,
            .globals = globals_bytes,
        })
    else
        semantic_mod.SemanticResult.initEmpty(arena);
    try type_refs.rebind(arena, &tree, &sem_result);
    const raw_diagnostics = try linter_mod.lintWithPath(arena, &tree, &sem_result, config, language, file_path);
    const diagnostics = filterDiagsByDisables(arena, raw_diagnostics, source) catch raw_diagnostics;

    // Serialize diagnostics into the caller's output buffer.
    if (out_len < 4) return 0;
    const out = out_ptr[0..out_len];

    // Write the count of diagnostics that fit, not the total: the out buffer
    // may run out before the last one.
    var pos: u32 = 4;
    var written: u32 = 0;
    for (diagnostics) |diag| {
        const w = serializeDiag(out, pos, diag) orelse break;
        pos = w;
        written += 1;
    }
    std.mem.writeInt(u32, out[0..4], written, .little);
    return pos;
}

/// Apply inline `/* eslint-disable ... */` directives to native diagnostics
/// — was previously a host-side concern, but the differential pipeline runs
/// native straight to the napi entry without the host's filter pass, so
/// disable directives in test fixtures (e.g. eslint-disable-next-line)
/// silently leaked through as native FPs.
fn filterDiagsByDisables(
    alloc: std.mem.Allocator,
    raw: []const linter_root.LintDiagnostic,
    source: []const u8,
) ![]const linter_root.LintDiagnostic {
    if (raw.len == 0) return raw;
    var disables = linter_root.inline_disable.InlineDisables.parse(alloc, source) catch return raw;
    defer disables.deinit();
    if (disables.directives.len == 0) return raw;
    // Build a small line_starts table on the fly — the host's table isn't
    // available here, but it's O(N) once per source and the differential
    // dwarfs the cost vs the lint pass.
    var ls: std.ArrayList(u32) = .empty;
    defer ls.deinit(alloc);
    try ls.append(alloc, 0);
    for (source, 0..) |c, i| if (c == '\n') try ls.append(alloc, @intCast(i + 1));
    return linter_mod.filterByInlineDisables(alloc, raw, &disables, ls.items, source);
}

// Wire format per diagnostic (little-endian):
//   u16 rule_index
//   u32 span.start
//   u32 span.end
//   u8  flags           bits 0-1 = severity (1=warn, 2=error)
//                       bit 2    = has_fix
//                       bit 3    = has_message_id
//                       bit 4    = has_message_data
//                       bit 5    = has_suggestions
//   if has_message_id:   u8 msg_id_len + bytes
//   if has_fix:          u32 fix.start + u32 fix.end + u16 text_len + text bytes
//   if has_message_data: u8 count, then per entry: u8 key_len, key bytes,
//                                                  u16 val_len, val bytes
//   if has_suggestions:  u8 count, then per entry:
//                          u8  msg_id_len + bytes
//                          u32 fix.start + u32 fix.end + u16 text_len + text bytes
fn serializeDiag(out: []u8, pos_in: u32, diag: linter_root.LintDiagnostic) ?u32 {
    var pos = pos_in;
    if (pos + 11 > out.len) return null;
    std.mem.writeInt(u16, out[pos..][0..2], diag.rule_index, .little); pos += 2;
    std.mem.writeInt(u32, out[pos..][0..4], diag.span.start, .little); pos += 4;
    std.mem.writeInt(u32, out[pos..][0..4], diag.span.end,   .little); pos += 4;
    const sev_val: u8 = switch (diag.severity) { .@"error" => 2, .warning => 1, else => 1 };
    const has_fix:      u8 = if (diag.fix != null) 0x04 else 0;
    const has_msg_id:   u8 = if (diag.message_id != null) 0x08 else 0;
    const has_msg_data: u8 = if (diag.message_data != null and diag.message_data.?.len > 0) 0x10 else 0;
    const has_sugg:     u8 = if (diag.suggestions != null and diag.suggestions.?.len > 0) 0x20 else 0;
    out[pos] = sev_val | has_fix | has_msg_id | has_msg_data | has_sugg; pos += 1;
    if (diag.message_id) |mid| {
        const mlen: u8 = @intCast(@min(mid.len, 0xFF));
        if (pos + 1 + mlen > out.len) return null;
        out[pos] = mlen; pos += 1;
        @memcpy(out[pos..][0..mlen], mid[0..mlen]); pos += mlen;
    }
    if (diag.fix) |fix| {
        const tlen: u16 = @intCast(@min(fix.text.len, 0xFFFF));
        if (pos + 10 + tlen > out.len) return null;
        std.mem.writeInt(u32, out[pos..][0..4], fix.span.start, .little); pos += 4;
        std.mem.writeInt(u32, out[pos..][0..4], fix.span.end,   .little); pos += 4;
        std.mem.writeInt(u16, out[pos..][0..2], tlen,           .little); pos += 2;
        @memcpy(out[pos..][0..tlen], fix.text[0..tlen]); pos += tlen;
    }
    if (diag.message_data) |entries| if (entries.len > 0) {
        const count: u8 = @intCast(@min(entries.len, 0xFF));
        if (pos + 1 > out.len) return null;
        out[pos] = count; pos += 1;
        for (entries[0..count]) |e| {
            const klen: u8 = @intCast(@min(e.key.len, 0xFF));
            const vlen: u16 = @intCast(@min(e.val.len, 0xFFFF));
            if (pos + 1 + klen + 2 + vlen > out.len) return null;
            out[pos] = klen; pos += 1;
            @memcpy(out[pos..][0..klen], e.key[0..klen]); pos += klen;
            std.mem.writeInt(u16, out[pos..][0..2], vlen, .little); pos += 2;
            @memcpy(out[pos..][0..vlen], e.val[0..vlen]); pos += vlen;
        }
    };
    if (diag.suggestions) |sugg| if (sugg.len > 0) {
        const count: u8 = @intCast(@min(sugg.len, 0xFF));
        if (pos + 1 > out.len) return null;
        out[pos] = count; pos += 1;
        for (sugg[0..count]) |s| {
            const mlen: u8 = @intCast(@min(s.message_id.len, 0xFF));
            const tlen: u16 = @intCast(@min(s.fix.text.len, 0xFFFF));
            if (pos + 1 + mlen + 10 + tlen > out.len) return null;
            out[pos] = mlen; pos += 1;
            @memcpy(out[pos..][0..mlen], s.message_id[0..mlen]); pos += mlen;
            std.mem.writeInt(u32, out[pos..][0..4], s.fix.span.start, .little); pos += 4;
            std.mem.writeInt(u32, out[pos..][0..4], s.fix.span.end,   .little); pos += 4;
            std.mem.writeInt(u16, out[pos..][0..2], tlen,             .little); pos += 2;
            @memcpy(out[pos..][0..tlen], s.fix.text[0..tlen]); pos += tlen;
        }
    };
    return pos;
}

// ── Layer 2: NAPI Wrappers ───────────────────────────────────────
// Thin JS value marshalling around the core C ABI functions.

const n = struct {
    const Env = *anyopaque;
    const Value = *anyopaque;
    const CallbackInfo = *anyopaque;
    const Status = c_int;

    const OK: Status = 0;
    const AUTO_LENGTH: usize = std.math.maxInt(usize);

    const Callback = *const fn (Env, CallbackInfo) callconv(.c) ?Value;

    // NAPI functions — symbols resolved at load time by the JS runtime.
    extern fn napi_get_cb_info(env: Env, info: CallbackInfo, argc: *usize, argv: [*]Value, this_arg: ?*anyopaque, data: ?*anyopaque) Status;
    extern fn napi_get_arraybuffer_info(env: Env, value: Value, data: *?*anyopaque, length: *usize) Status;
    // Weak: Bun (1.3.14) doesn't export it. macOS binds lazily, so a strong
    // import only failed if it was called, but Linux resolves every import at
    // dlopen and refused to load ez.node at all. Null when absent.
    const napi_get_shared_arraybuffer_info = @extern(
        ?*const fn (env: Env, value: Value, data: *?*anyopaque, length: *usize) callconv(.c) Status,
        .{ .name = "napi_get_shared_arraybuffer_info", .linkage = .weak },
    );
    extern fn napi_get_value_uint32(env: Env, value: Value, result: *u32) Status;
    extern fn napi_get_value_double(env: Env, value: Value, result: *f64) Status;
    extern fn napi_create_uint32(env: Env, value: u32, result: *Value) Status;
    extern fn napi_create_double(env: Env, value: f64, result: *Value) Status;
    extern fn napi_create_string_utf8(env: Env, str: [*]const u8, length: usize, result: *Value) Status;
    extern fn napi_create_function(env: Env, name: ?[*:0]const u8, length: usize, cb: Callback, data: ?*anyopaque, result: *Value) Status;
    extern fn napi_set_named_property(env: Env, object: Value, name: [*:0]const u8, value: Value) Status;
    extern fn napi_throw_error(env: Env, code: ?[*:0]const u8, msg: [*:0]const u8) Status;
    extern fn napi_get_value_string_utf8(env: Env, value: Value, buf: ?[*]u8, buf_size: usize, result: *usize) Status;
    extern fn napi_get_buffer_info(env: Env, value: Value, data: *?*anyopaque, length: *usize) Status;
    extern fn napi_is_array(env: Env, value: Value, result: *bool) Status;
    extern fn napi_get_array_length(env: Env, value: Value, result: *u32) Status;
    extern fn napi_get_element(env: Env, object: Value, index: u32, result: *Value) Status;
    extern fn napi_get_named_property(env: Env, object: Value, name: [*:0]const u8, result: *Value) Status;
    extern fn napi_typeof(env: Env, value: Value, result: *u32) Status;
    extern fn napi_create_array_with_length(env: Env, length: usize, result: *Value) Status;
    extern fn napi_create_object(env: Env, result: *Value) Status;
    extern fn napi_set_element(env: Env, object: Value, index: u32, value: Value) Status;
    extern fn napi_get_typedarray_info(env: Env, typedarray: Value, type_out: ?*c_uint, length: *usize, data: *?*anyopaque, arraybuffer: ?*Value, byte_offset: ?*usize) Status;
    extern fn napi_create_arraybuffer(env: Env, byte_length: usize, data: *?*anyopaque, result: *Value) Status;
};

/// Extract a raw pointer from an ArrayBuffer or SharedArrayBuffer.
/// Returns null if the value is neither.
fn getAnyBufferPtr(env: n.Env, val: n.Value, out_len: *usize) ?[*]u8 {
    var data: ?*anyopaque = null;
    if (n.napi_get_arraybuffer_info(env, val, &data, out_len) == n.OK) {
        return @ptrCast(data orelse return null);
    }
    if (n.napi_get_shared_arraybuffer_info) |get_shared_info| {
        if (get_shared_info(env, val, &data, out_len) == n.OK) {
            return @ptrCast(data orelse return null);
        }
    }
    return null;
}

// ── Config helpers ────────────────────────────────────────────────

/// Single-slot cache for the most recently parsed config.  Callers of
/// NAPI linting typically reuses the same config bytes across files, so
/// hashing the incoming bytes and reusing the previously parsed Config
/// skips a ~10ms JSON parse per file.
///
/// `threadlocal` because Bun.Worker pools call into NAPI from multiple OS
/// threads concurrently — the cache used to be plain globals (single-thread
/// assumption), which raced: thread A would `cached.deinit()` (when its hash
/// missed) and free the Config that thread B was still using via the
/// returned `*const Config` pointer.  Symptom: ezlint multi-file runs gave
/// non-deterministic diag counts (e.g. 4/5 runs at 1730, 1/5 at 822).
/// Per-thread cache: ~10KB × N threads, same hit rate (each worker tends
/// to lint many files with the same config).
threadlocal var tl_config_cache_hash: u64 = 0;
threadlocal var tl_config_cache: ?linter_root.config.Config = null;

/// Build (or reuse) a Config from a JSON-encoded ESLint config object.
/// Returns a pointer into the cache — callers must NOT call deinit on it.
/// Expected format: {"rules":{"name": sev | [sev, opts...]}, "settings":{...}, "languageOptions":{...}}
/// Unrecognised rule names are ignored. Rules not in the JSON default to .off.
fn configFromJson(bytes: []const u8) *const linter_root.config.Config {
    const hash = std.hash.Wyhash.hash(0, bytes);
    if (tl_config_cache) |*cached| {
        if (tl_config_cache_hash == hash) return cached;
        cached.deinit();
        tl_config_cache = null;
    }
    var config = linter_root.config.parseConfigJson(std.heap.page_allocator, bytes) catch {
        tl_config_cache = linter_root.config.Config.initAllOff(std.heap.page_allocator);
        tl_config_cache_hash = hash;
        return &tl_config_cache.?;
    };
    // Override the table with .off as default: only explicitly configured rules run.
    config.buildSeverityTableWithDefault(.off);
    tl_config_cache = config;
    tl_config_cache_hash = hash;
    return &tl_config_cache.?;
}

/// Try to read a Uint8Array (TypedArray) argument as a byte slice.
/// Returns null if the value is not a TypedArray or is empty.
fn getOptionalConfigBytes(env: n.Env, val: n.Value) ?[]const u8 {
    var length: usize = 0;
    var data: ?*anyopaque = null;
    if (n.napi_get_typedarray_info(env, val, null, &length, &data, null, null) == n.OK) {
        if (data) |ptr| {
            if (length > 0) return @as([*]const u8, @ptrCast(ptr))[0..length];
        }
    }
    return null;
}

/// Module initialization — called by Node.js when loading the .node addon.
pub export fn napi_register_module_v1(env: n.Env, exports: n.Value) n.Value {
    registerFn(env, exports, "parse", napiParse);
    registerFn(env, exports, "parseLean", napiParseLean);
    registerFn(env, exports, "parseFile", napiParseFile);
    registerFn(env, exports, "lint", napiLint);
    registerFn(env, exports, "parseAndLint", napiParseAndLint);
    registerFn(env, exports, "parseAndLintFile", napiParseAndLintFile);
    registerFn(env, exports, "discoverFiles", napiDiscoverFiles);
    registerFn(env, exports, "getNativeRules", napiGetNativeRules);
    registerFn(env, exports, "tagCount", napiTagCount);
    registerFn(env, exports, "tagName", napiTagName);
    registerFn(env, exports, "bindingKindNames", napiBindingKindNames);
    registerFn(env, exports, "zigMemoryUsed", napiZigMemoryUsed);
    registerFn(env, exports, "bufferLayout", napiBufferLayout);
    registerFn(env, exports, "setMaxBufferBytes", napiSetMaxBufferBytes);
    return exports;
}

// ── bufferLayout() → { version, headerSize, <field>: offset, ... } ──
//
// The BufferHeader layout this binding writes. js/index.js checks its own
// offsets against it at load, so a mismatched index.js / ez.node pair fails
// with a clear error instead of reading garbage.
fn napiBufferLayout(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    _ = info;
    var obj: n.Value = undefined;
    if (n.napi_create_object(env, &obj) != n.OK) return null;
    const H = js_buffer.BufferHeader;
    const fields = .{
        .{ "version", js_buffer.VERSION },
        .{ "headerSize", js_buffer.HEADER_SIZE },
        .{ "sourceLen", @offsetOf(H, "source_len") },
        .{ "sourceOffset", @offsetOf(H, "source_offset") },
        .{ "sourceType", @offsetOf(H, "source_type") },
        .{ "parseErrorCount", @offsetOf(H, "parse_error_count") },
        .{ "parseErrorOffset", @offsetOf(H, "parse_error_offset") },
        .{ "parseErrorMessageOffset", @offsetOf(H, "parse_error_message_offset") },
        .{ "parseErrorMessageLen", @offsetOf(H, "parse_error_message_len") },
    };
    inline for (fields) |f| {
        var v: n.Value = undefined;
        if (n.napi_create_uint32(env, @intCast(f[1]), &v) != n.OK) return null;
        _ = n.napi_set_named_property(env, obj, f[0], v);
    }
    return obj;
}

fn registerFn(env: n.Env, exports: n.Value, name: [*:0]const u8, cb: n.Callback) void {
    var func: n.Value = undefined;
    if (n.napi_create_function(env, name, n.AUTO_LENGTH, cb, null, &func) == n.OK) {
        _ = n.napi_set_named_property(env, exports, name, func);
    }
}

// ── parse(buffer, sourceStart, sourceLen, lang) → bytesUsed ─────

/// Lean parse: lex + parse only. Apples-to-apples vs oxc-parser parseSync.
/// Args: (buf, source_start, source_len, lang) → bytes_used
fn napiParseLean(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 4;
    var argv: [4]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;
    if (argc < 4) {
        _ = n.napi_throw_error(env, null, "parseLean(buffer, sourceStart, sourceLen, lang): 4 args required");
        return null;
    }
    var buf_data: ?*anyopaque = null;
    var buf_len: usize = 0;
    if (n.napi_get_arraybuffer_info(env, argv[0], &buf_data, &buf_len) != n.OK) {
        _ = n.napi_throw_error(env, null, "first argument must be an ArrayBuffer");
        return null;
    }
    const buf_ptr: [*]u8 = @ptrCast(buf_data orelse {
        _ = n.napi_throw_error(env, null, "ArrayBuffer data is null");
        return null;
    });
    var source_start: u32 = 0;
    var source_len: u32 = 0;
    var lang_val: u32 = 0;
    _ = n.napi_get_value_uint32(env, argv[1], &source_start);
    _ = n.napi_get_value_uint32(env, argv[2], &source_len);
    _ = n.napi_get_value_uint32(env, argv[3], &lang_val);
    const result = parseLeanImpl(buf_ptr, @intCast(buf_len), source_start, source_len, lang_val) catch 0;
    var js_result: n.Value = undefined;
    if (n.napi_create_uint32(env, result, &js_result) != n.OK) return null;
    return js_result;
}

fn napiParse(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 5; // allow optional 5th globals arg
    var argv: [5]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;

    if (argc < 4) {
        _ = n.napi_throw_error(env, null, "parse(buffer, sourceStart, sourceLen, lang[, globals]): 4 args required");
        return null;
    }

    // ArrayBuffer or SharedArrayBuffer → raw pointer
    var buf_len: usize = 0;
    const buf_ptr = getAnyBufferPtr(env, argv[0], &buf_len) orelse {
        _ = n.napi_throw_error(env, null, "first argument must be an ArrayBuffer or SharedArrayBuffer");
        return null;
    };

    var source_start: u32 = 0;
    var source_len: u32 = 0;
    var lang_val: u32 = 0;
    _ = n.napi_get_value_uint32(env, argv[1], &source_start);
    _ = n.napi_get_value_uint32(env, argv[2], &source_len);
    _ = n.napi_get_value_uint32(env, argv[3], &lang_val);

    // Optional 5th arg: null-separated globals Uint8Array (Buffer or Uint8Array)
    const globals: []const u8 = if (argc >= 5) (getOptionalConfigBytes(env, argv[4]) orelse &.{}) else &.{};

    const run = ParseRun{ .parse_options = parseOptionsFromLang(lang_val), .globals = globals };
    if (source_start > buf_len or source_len > buf_len - source_start) {
        writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
        return returnU32(env, 0);
    }
    const result = run.call(buf_ptr, @intCast(buf_len), source_start, source_len) catch |e|
        reportParseError(e, buf_ptr, buf_len, buf_ptr[source_start .. source_start + source_len], run);
    if (result == 0 and !failureWritten()) writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);

    var js_result: n.Value = undefined;
    if (n.napi_create_uint32(env, result, &js_result) != n.OK) return null;
    return js_result;
}

// ── readFileIntoBuf: shared helper for parseFile / parseAndLintFile ──
//
// Opens the file, reads it into buf tail. On success returns {source_start, source_len}.
// On "buffer too small": writes needed file size at buf[0..4] and returns error.
// Caller is responsible for ensuring buf_len >= HEADER_SIZE.

const ReadFileResult = struct { source_start: u32, source_len: u32 };

/// Lazily-created blocking I/O for cross-platform file ops (Io.Dir.statFile/
/// readFile). The raw libc `std.c` file APIs aren't portable — `std.c.Stat` is
/// `void` on linux — so file access goes through this Zig's `Io` abstraction
/// (the same path src/main.zig uses). Created once; sequential use.
var g_io_threaded: std.Io.Threaded = undefined;
var g_io_ready: bool = false;
fn getIo() std.Io {
    if (!g_io_ready) {
        g_io_threaded = std.Io.Threaded.init(std.heap.c_allocator, .{});
        g_io_ready = true;
    }
    return g_io_threaded.io();
}

fn readFileIntoBuf(buf_ptr: [*]u8, buf_len: u32, path_z: [:0]const u8) !ReadFileResult {
    const io = getIo();
    const path = std.mem.span(path_z.ptr);
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return error.FileStatFailed;
    if (st.size == 0) return .{ .source_start = buf_len, .source_len = 0 };
    if (st.size >= buf_len) {
        // Signal "buffer too small" — write needed size at buf[0..4].
        const needed: *align(1) u32 = @ptrCast(buf_ptr);
        needed.* = @intCast(st.size);
        return error.BufferTooSmall;
    }
    const file_size: u32 = @intCast(st.size);
    const source_start = buf_len - file_size;
    // Read the file into the tail of the buffer.
    const dst = buf_ptr[source_start..buf_len];
    const got = std.Io.Dir.cwd().readFile(io, path, dst) catch return error.ReadFailed;
    if (got.len != file_size) return error.ReadFailed;
    return .{ .source_start = source_start, .source_len = file_size };
}

// The `lang` argument of parse/parseFile/parseAndLint/parseAndLintFile packs
// the source type with the Language enum: bit 7 = module, bit 6 = globalReturn
// (CommonJS-style top level), bits 0–5 = Language; bit 8 = lintOnParseError
// (parseAndLint / parseAndLintFile only).
comptime {
    // langOf keeps 6 bits for the Language enum.
    const info = @typeInfo(Language).@"enum";
    std.debug.assert(info.field_values.len < 64);
    for (info.field_values) |v| std.debug.assert(v < 64);
}
// Bits 0–5 encode Language, bit 6 globalReturn, bit 7 module, and
// bit 9 legacy TypeScript decorators. Bit 8 is used by the lint runner.
fn parseOptionsFromLang(lang_val: u32) parser_mod.Parser.ParseOptions {
    return .{
        .language = @enumFromInt(langOf(lang_val)),
        .is_module = (lang_val & 0x80) != 0,
        .global_return = (lang_val & 0x40) != 0,
        .experimental_decorators = experimentalDecoratorsFlag(lang_val),
        .emit_events = true,
    };
}

fn langOf(lang_val: u32) u8 {
    return @intCast(lang_val & 0x3F);
}
fn experimentalDecoratorsFlag(lang_val: u32) bool {
    return (lang_val & 0x200) != 0;
}
/// Bit 8 (parseAndLint / parseAndLintFile): run rules even when the file has
/// parse errors — for files the user's config parses with a custom parser.
fn lintOnParseErrorFlag(lang_val: u32) bool {
    return (lang_val & 0x100) != 0;
}

// ── parseFile(buf, path, lang) → bytesUsed ──────────────────────
//
// Single NAPI call: reads file + parses. Returns bytesUsed on success.
// Returns 0 on error. If buffer too small, buf[0..4] = needed file size.

fn napiParseFile(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 3;
    var argv: [3]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;
    if (argc < 3) {
        _ = n.napi_throw_error(env, null, "parseFile(buf, path, lang): 3 args required");
        return null;
    }

    var buf_data: ?*anyopaque = null;
    var buf_len: usize = 0;
    if (n.napi_get_arraybuffer_info(env, argv[0], &buf_data, &buf_len) != n.OK) return null;
    const buf_ptr: [*]u8 = @ptrCast(buf_data orelse return returnU32(env, 0));

    var path_stack: [4096]u8 = undefined;
    var written: usize = 0;
    _ = n.napi_get_value_string_utf8(env, argv[1], &path_stack, path_stack.len, &written);
    if (written == 0 or written >= path_stack.len) return returnU32(env, 0);
    path_stack[written] = 0;
    const path_z: [:0]const u8 = path_stack[0..written :0];

    var lang_val: u32 = 0;
    _ = n.napi_get_value_uint32(env, argv[2], &lang_val);

    const run = ParseRun{ .parse_options = parseOptionsFromLang(lang_val), .globals = &.{} };
    return returnU32(env, runOnFile(buf_ptr, buf_len, path_z, run));
}

// ── parseAndLintFile(buf, path, lang, outBuf[, configBuf]) → bytesUsed ──

fn napiParseAndLintFile(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 5;
    var argv: [5]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;
    if (argc < 4) {
        _ = n.napi_throw_error(env, null, "parseAndLintFile(buf, path, lang, outBuf[, configBuf]): 4 args required");
        return null;
    }

    var buf_data: ?*anyopaque = null;
    var buf_len: usize = 0;
    if (n.napi_get_arraybuffer_info(env, argv[0], &buf_data, &buf_len) != n.OK) return null;
    const buf_ptr: [*]u8 = @ptrCast(buf_data orelse return returnU32(env, 0));

    var path_stack: [4096]u8 = undefined;
    var written: usize = 0;
    _ = n.napi_get_value_string_utf8(env, argv[1], &path_stack, path_stack.len, &written);
    if (written == 0 or written >= path_stack.len) return returnU32(env, 0);
    path_stack[written] = 0;
    const path_z: [:0]const u8 = path_stack[0..written :0];

    var lang_val: u32 = 0;
    _ = n.napi_get_value_uint32(env, argv[2], &lang_val);

    var out_data: ?*anyopaque = null;
    var out_len: usize = 0;
    if (n.napi_get_arraybuffer_info(env, argv[3], &out_data, &out_len) != n.OK) return null;
    const out_ptr: [*]u8 = @ptrCast(out_data orelse return returnU32(env, 0));

    // Config is cached by content hash in configFromJson — don't deinit.
    var config_ptr: ?*const linter_root.config.Config = null;
    if (argc >= 5) {
        if (getOptionalConfigBytes(env, argv[4])) |bytes| {
            config_ptr = configFromJson(bytes);
        }
    }

    const run = ParseAndLintRun{
        .parse_options = parseOptionsFromLang(lang_val),
        .lint_on_parse_error = lintOnParseErrorFlag(lang_val), .globals = &.{},
        .out_ptr = out_ptr, .out_len = @intCast(out_len), .config = config_ptr,
    };
    return returnU32(env, runOnFile(buf_ptr, buf_len, path_z, run));
}

// ── parseAndLint(buf, sourceStart, sourceLen, lang, outBuf[, configBuf, globals]) → bytesUsed ──
//
// Source-string variant of parseAndLintFile: parse + lint in one call, sharing the parse tree.
// lang encodes is_module in bit 7 (same convention as napiParse).
// outBuf receives compact binary diagnostics (same format as napiLint).
// Returns AST bytesUsed (same as napiParse) on success, 0 on error.

fn napiParseAndLint(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 7;
    var argv: [7]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;
    if (argc < 5) {
        _ = n.napi_throw_error(env, null, "parseAndLint(buf, sourceStart, sourceLen, lang, outBuf[, configBuf, globals]): 5 args required");
        return null;
    }

    // ArrayBuffer or SharedArrayBuffer → raw pointer (workers pass SAB for zero-copy AST sharing)
    var buf_len: usize = 0;
    const buf_ptr = getAnyBufferPtr(env, argv[0], &buf_len) orelse return returnU32(env, 0);

    var source_start: u32 = 0;
    var source_len: u32 = 0;
    var lang_val: u32 = 0;
    _ = n.napi_get_value_uint32(env, argv[1], &source_start);
    _ = n.napi_get_value_uint32(env, argv[2], &source_len);
    _ = n.napi_get_value_uint32(env, argv[3], &lang_val);

    var out_data: ?*anyopaque = null;
    var out_buf_len: usize = 0;
    if (n.napi_get_arraybuffer_info(env, argv[4], &out_data, &out_buf_len) != n.OK) return null;
    const out_ptr: [*]u8 = @ptrCast(out_data orelse return returnU32(env, 0));

    var config_ptr: ?*const linter_root.config.Config = null;
    if (argc >= 6) {
        if (getOptionalConfigBytes(env, argv[5])) |bytes| {
            config_ptr = configFromJson(bytes);
        }
    }

    const globals: []const u8 = if (argc >= 7) (getOptionalConfigBytes(env, argv[6]) orelse &.{}) else &.{};

    const run = ParseAndLintRun{
        .parse_options = parseOptionsFromLang(lang_val),
        .lint_on_parse_error = lintOnParseErrorFlag(lang_val), .globals = globals,
        .out_ptr = out_ptr, .out_len = @intCast(out_buf_len), .config = config_ptr,
    };
    if (source_start > buf_len or source_len > buf_len - source_start) {
        writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
        return returnU32(env, 0);
    }
    const bytes_used = run.call(buf_ptr, @intCast(buf_len), source_start, source_len) catch |e|
        reportParseError(e, buf_ptr, buf_len, buf_ptr[source_start .. source_start + source_len], run);
    if (bytes_used == 0 and !failureWritten()) writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
    return returnU32(env, bytes_used);
}

// ── Failure status for parse / parseFile / parseAndLint / parseAndLintFile ──
//
// These return 0 on failure and then describe the failure in the first two
// header words of the buffer (only when the buffer is at least 8 bytes):
//   buf[0..4] = buffer size in bytes that the parse needs (FAIL_NEED_BYTES)
//   buf[4..8] = FAIL_* reason code
// FAIL_NEED_BYTES is the only failure worth retrying: grow the buffer to the
// reported size (plus a small margin; the threads that share the buffer do not
// lay it out identically every run) and parse again. The size is measured by
// parsing once more into a scratch buffer of up to the measure limit.
pub const FAIL_NEED_BYTES: u32 = 1;
/// The source does not parse (or reading the file failed); do not retry.
pub const FAIL_INVALID: u32 = 2;
/// The parse needs more than the measure limit (setMaxBufferBytes); buf[0..4]
/// holds the limit.
pub const FAIL_TOO_LARGE: u32 = 3;

/// Largest scratch buffer measureNeed may reserve. Set from JS through
/// setMaxBufferBytes (the library's maxBufferBytes). Offsets are u32 and the
/// JS side never allocates more than 2^31, so neither does this.
/// Threadlocal: worker threads each run their own JS and set their own limit.
threadlocal var g_measure_limit: usize = 512 * 1024 * 1024;
const MEASURE_LIMIT_MAX: usize = 1 << 31;

fn writeFailure(buf_ptr: [*]u8, buf_len: usize, needed: usize, code: u32) void {
    if (buf_len < 8) return;
    const words: *align(1) [2]u32 = @ptrCast(buf_ptr);
    words[0] = @intCast(@min(needed, std.math.maxInt(u32)));
    words[1] = code;
    tl_failure_written = true;
}

/// Measure the buffer size `run` needs for `source`: copy the source to the
/// tail of a scratch buffer of g_measure_limit bytes (pages are committed only
/// as the parse touches them, so this costs what the parse really uses) and
/// run it there. Writes FAIL_NEED_BYTES with the size, FAIL_TOO_LARGE, or
/// FAIL_INVALID into `buf_ptr`, and returns 0 for the caller to hand back.
fn measureNeed(buf_ptr: [*]u8, buf_len: usize, source: []const u8, run: anytype) u32 {
    const limit = g_measure_limit;
    if (source.len + js_buffer.HEADER_SIZE + 64 > limit) {
        writeFailure(buf_ptr, buf_len, limit, FAIL_TOO_LARGE);
        return 0;
    }
    const scratch = std.heap.page_allocator.alloc(u8, limit) catch {
        writeFailure(buf_ptr, buf_len, limit, FAIL_TOO_LARGE);
        return 0;
    };
    defer std.heap.page_allocator.free(scratch);
    const source_start: u32 = @intCast(limit - source.len);
    @memcpy(scratch[source_start..], source);
    tl_last_bump_need = 0;
    const ok = run.call(scratch.ptr, @as(u32, @intCast(limit)), source_start, @as(u32, @intCast(source.len)));
    // The measuring parse may have stashed pointers into the scratch buffer.
    type_ffi.invalidateReuseStash();
    if (ok) |_| {
        const needed = js_buffer.HEADER_SIZE + tl_last_bump_need + source.len;
        writeFailure(buf_ptr, buf_len, needed, FAIL_NEED_BYTES);
    } else |e| {
        if (e == error.OutOfMemory)
            writeFailure(buf_ptr, buf_len, limit, FAIL_TOO_LARGE)
        else
            writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
    }
    return 0;
}

/// Map a parse error to the failure status: out of buffer → measure the real
/// need with `run`; anything else is invalid source and must not be retried.
fn reportParseError(e: anyerror, buf_ptr: [*]u8, buf_len: usize, source: []const u8, run: anytype) u32 {
    if (e != error.OutOfMemory) {
        writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
        return 0;
    }
    return measureNeed(buf_ptr, buf_len, source, run);
}

/// True when the parse already wrote a failure status (writeFailure) — the
/// impls also return 0 without one for bad arguments.
threadlocal var tl_failure_written: bool = false;
fn failureWritten() bool {
    return tl_failure_written;
}

const ParseRun = struct {
    parse_options: parser_mod.Parser.ParseOptions,
    globals: []const u8,
    fn call(self: ParseRun, p: [*]u8, len: u32, start: u32, slen: u32) !u32 {
        tl_failure_written = false;
        return parseImpl(p, len, start, slen, self.parse_options, self.globals);
    }
};

const ParseAndLintRun = struct {
    parse_options: parser_mod.Parser.ParseOptions,
    lint_on_parse_error: bool,
    globals: []const u8,
    out_ptr: [*]u8,
    out_len: u32,
    config: ?*const linter_root.config.Config,
    fn call(self: ParseAndLintRun, p: [*]u8, len: u32, start: u32, slen: u32) !u32 {
        tl_failure_written = false;
        return parseAndLintImpl(p, len, start, slen, self.parse_options,
            self.lint_on_parse_error, self.globals, self.out_ptr, self.out_len, self.config);
    }
};

/// Read `path_z` into the tail of the buffer and run `run` on it, writing the
/// failure status on failure. A file that does not fit is read into memory
/// and measured, so the caller learns the full size the parse needs.
fn runOnFile(buf_ptr: [*]u8, buf_len: usize, path_z: [:0]const u8, run: anytype) u32 {
    const file_info = readFileIntoBuf(buf_ptr, @intCast(buf_len), path_z) catch |e| {
        if (e != error.BufferTooSmall) {
            writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
            return 0;
        }
        const io = getIo();
        const path = std.mem.span(path_z.ptr);
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
            writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
            return 0;
        };
        if (st.size + js_buffer.HEADER_SIZE + 64 > g_measure_limit) {
            writeFailure(buf_ptr, buf_len, g_measure_limit, FAIL_TOO_LARGE);
            return 0;
        }
        const src = std.heap.page_allocator.alloc(u8, @intCast(st.size)) catch {
            writeFailure(buf_ptr, buf_len, g_measure_limit, FAIL_TOO_LARGE);
            return 0;
        };
        defer std.heap.page_allocator.free(src);
        const got = std.Io.Dir.cwd().readFile(io, path, src) catch {
            writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
            return 0;
        };
        return measureNeed(buf_ptr, buf_len, got, run);
    };
    const used = run.call(buf_ptr, @intCast(buf_len), file_info.source_start, file_info.source_len) catch |e|
        return reportParseError(e, buf_ptr, buf_len, buf_ptr[file_info.source_start .. file_info.source_start + file_info.source_len], run);
    if (used == 0 and !failureWritten()) writeFailure(buf_ptr, buf_len, 0, FAIL_INVALID);
    return used;
}

fn napiSetMaxBufferBytes(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 1;
    var argv: [1]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;
    var v: f64 = 0;
    if (argc >= 1 and n.napi_get_value_double(env, argv[0], &v) == n.OK and v >= 1) {
        g_measure_limit = if (v >= @as(f64, @floatFromInt(MEASURE_LIMIT_MAX))) MEASURE_LIMIT_MAX else @intFromFloat(v);
    }
    return returnU32(env, 0);
}

fn returnU32(env: n.Env, val: u32) ?n.Value {
    var result: n.Value = undefined;
    if (n.napi_create_uint32(env, val, &result) != n.OK) return null;
    return result;
}

// ── lint(srcBuf, sourceStart, sourceLen, lang, outBuf[, configBuf]) → bytesWritten ──

fn napiLint(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 6;
    var argv: [6]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;

    if (argc < 5) {
        _ = n.napi_throw_error(env, null, "lint(srcBuf, sourceStart, sourceLen, lang, outBuf[, configBuf]): 5 args required");
        return null;
    }

    // Source ArrayBuffer
    var src_data: ?*anyopaque = null;
    var src_buf_len: usize = 0;
    if (n.napi_get_arraybuffer_info(env, argv[0], &src_data, &src_buf_len) != n.OK) {
        _ = n.napi_throw_error(env, null, "first argument must be an ArrayBuffer");
        return null;
    }
    const buf_ptr: [*]u8 = @ptrCast(src_data orelse return null);

    var source_start: u32 = 0;
    var source_len: u32 = 0;
    var lang_val: u32 = 0;
    _ = n.napi_get_value_uint32(env, argv[1], &source_start);
    _ = n.napi_get_value_uint32(env, argv[2], &source_len);
    _ = n.napi_get_value_uint32(env, argv[3], &lang_val);

    // Output ArrayBuffer
    var out_data: ?*anyopaque = null;
    var out_buf_len: usize = 0;
    if (n.napi_get_arraybuffer_info(env, argv[4], &out_data, &out_buf_len) != n.OK) {
        _ = n.napi_throw_error(env, null, "fifth argument must be an ArrayBuffer");
        return null;
    }
    const out_ptr: [*]u8 = @ptrCast(out_data orelse return null);

    // Optional config Uint8Array (arg 6) — cached by content hash; don't deinit.
    var config_ptr: ?*const linter_root.config.Config = null;
    if (argc >= 6) {
        if (getOptionalConfigBytes(env, argv[5])) |bytes| {
            config_ptr = configFromJson(bytes);
        }
    }

    const bytes_written = lintImpl(
        buf_ptr, @intCast(src_buf_len),
        source_start, source_len, lang_val,
        out_ptr, @intCast(out_buf_len),
        config_ptr, "",
    ) catch 0;

    var js_result: n.Value = undefined;
    if (n.napi_create_uint32(env, bytes_written, &js_result) != n.OK) return null;
    return js_result;
}

// ── getNativeRules() → Array<{name,index,category,defaultSeverity}> ─

fn napiGetNativeRules(env: n.Env, _: n.CallbackInfo) callconv(.c) ?n.Value {
    const count = linter_root.rules.count;
    var result: n.Value = undefined;
    if (n.napi_create_array_with_length(env, count, &result) != n.OK) return null;

    const cat_names = [_][]const u8{ "correctness", "suspicious", "style", "performance" };
    // RuleSeverity: off=0, warning=1, error=2
    const sev_names = [_][]const u8{ "off", "warning", "error" };

    for (0..count) |i| {
        var obj: n.Value = undefined;
        if (n.napi_create_object(env, &obj) == n.OK) {
            var v: n.Value = undefined;
            const rule_name = linter_mod.rule_names[i];
            if (n.napi_create_string_utf8(env, rule_name.ptr, rule_name.len, &v) == n.OK)
                _ = n.napi_set_named_property(env, obj, "name", v);
            if (n.napi_create_uint32(env, @intCast(i), &v) == n.OK)
                _ = n.napi_set_named_property(env, obj, "index", v);
            const cat = cat_names[@intFromEnum(linter_mod.rule_categories[i])];
            if (n.napi_create_string_utf8(env, cat.ptr, cat.len, &v) == n.OK)
                _ = n.napi_set_named_property(env, obj, "category", v);
            const sev = sev_names[@intFromEnum(linter_mod.default_severities[i])];
            if (n.napi_create_string_utf8(env, sev.ptr, sev.len, &v) == n.OK)
                _ = n.napi_set_named_property(env, obj, "defaultSeverity", v);
            _ = n.napi_set_element(env, result, @intCast(i), obj);
        }
    }

    return result;
}

// ── File discovery helpers ───────────────────────────────────────

/// JS/TS source extensions (matches the JS-side JS_EXTS set).
fn hasJsExtension(name: []const u8) bool {
    const exts = [_][]const u8{ ".tsx", ".jsx", ".mts", ".cts", ".mjs", ".cjs", ".ts", ".js" };
    inline for (exts) |ext| {
        if (std.mem.endsWith(u8, name, ext)) return true;
    }
    return false;
}

/// True for .d.ts / .d.mts / .d.cts declaration files — always skipped.
fn isDtsFile(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".d.ts") or
           std.mem.endsWith(u8, name, ".d.mts") or
           std.mem.endsWith(u8, name, ".d.cts");
}

const FileEntry = struct { path: [:0]const u8, size: u32 };

/// fstatat(AT_FDCWD, path, ...) — portable replacement for stat() on the path.
/// Works on macOS and Linux; follows symlinks (flag = 0).
fn statPath(path_z: [:0]const u8, st: *std.Io.File.Stat) bool {
    st.* = std.Io.Dir.cwd().statFile(getIo(), std.mem.span(path_z.ptr), .{}) catch return false;
    return true;
}

/// Recursively walk an open directory via `Io.Dir.iterate`, collecting JS source
/// files (with size). Cross-platform — unlike POSIX opendir/readdir it works on
/// Windows. Subdirectories are opened relative to the parent handle; the full
/// path (for later reading) is rebuilt for the FileEntry list.
fn walkDir(
    io: std.Io,
    dir: std.Io.Dir,
    dir_path: []const u8,
    list: *std.ArrayList(FileEntry),
    alloc: std.mem.Allocator,
) void {
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        const name = entry.name; // valid until the next it.next()
        if (name.len == 0 or name[0] == '.') continue;
        if (std.mem.eql(u8, name, "node_modules")) continue;

        // iterate may report `.unknown` on some filesystems — resolve via stat.
        var kind = entry.kind;
        if (kind == .unknown) {
            const st = dir.statFile(io, name, .{}) catch continue;
            kind = st.kind;
        }

        if (kind == .directory) {
            const sub_path = std.fs.path.join(alloc, &.{ dir_path, name }) catch continue;
            var child = dir.openDir(io, name, .{ .iterate = true }) catch continue;
            defer child.close(io);
            walkDir(io, child, sub_path, list, alloc);
        } else if (kind == .file or kind == .sym_link) {
            if (!hasJsExtension(name)) continue;
            if (isDtsFile(name)) continue;
            const joined = std.fs.path.join(alloc, &.{ dir_path, name }) catch continue;
            const path_z = blk: {
                const buf = alloc.allocSentinel(u8, joined.len, 0) catch continue;
                @memcpy(buf, joined);
                break :blk buf;
            };
            const size: u32 = if (dir.statFile(io, name, .{})) |st|
                @intCast(@min(st.size, std.math.maxInt(u32)))
            else |_|
                0;
            list.append(alloc, .{ .path = path_z, .size = size }) catch {};
        }
    }
}

/// Add a single root path (file or directory) into `list`.
fn discoverRoot(root: []const u8, list: *std.ArrayList(FileEntry), alloc: std.mem.Allocator) void {
    const io = getIo();
    const root_z = blk: {
        const buf = alloc.allocSentinel(u8, root.len, 0) catch return;
        @memcpy(buf, root);
        break :blk buf;
    };

    var st: std.Io.File.Stat = undefined;
    if (!statPath(root_z, &st)) return;

    if (st.kind == .directory) {
        var dir = (if (std.fs.path.isAbsolute(root))
            std.Io.Dir.openDirAbsolute(io, root, .{ .iterate = true })
        else
            std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true })) catch return;
        defer dir.close(io);
        walkDir(io, dir, root, list, alloc);
    } else if (st.kind == .file or st.kind == .sym_link) {
        const basename = std.fs.path.basename(root);
        if (!hasJsExtension(basename) or isDtsFile(basename)) return;
        list.append(alloc, .{ .path = root_z, .size = @intCast(@min(st.size, std.math.maxInt(u32))) }) catch {};
    }
}

/// Serialize a file list for discoverFiles() return.
/// Format: u32 count, per entry: u16 path_len, u8[path_len] path, u32 size
fn serializeFileList(entries: []const FileEntry, allocator: std.mem.Allocator) ?[]const u8 {
    var total: usize = 4;
    for (entries) |e| total += 2 + e.path.len + 4;
    const buf = allocator.alloc(u8, total) catch return null;
    var pos: usize = 0;
    std.mem.writeInt(u32, buf[pos..][0..4], @intCast(entries.len), .little); pos += 4;
    for (entries) |e| {
        std.mem.writeInt(u16, buf[pos..][0..2], @intCast(e.path.len), .little); pos += 2;
        @memcpy(buf[pos..][0..e.path.len], e.path[0..e.path.len]); pos += e.path.len;
        std.mem.writeInt(u32, buf[pos..][0..4], e.size, .little); pos += 4;
    }
    return buf[0..pos];
}

/// Create a NAPI ArrayBuffer whose content is a copy of `bytes`.
/// JS callers wrap it with `new DataView(buf)` or `new Uint8Array(buf)`.
fn napiArrayBufferFrom(env: n.Env, bytes: []const u8) n.Value {
    var data: ?*anyopaque = null;
    var result: n.Value = undefined;
    if (n.napi_create_arraybuffer(env, bytes.len, &data, &result) != n.OK) return result;
    if (data) |d| @memcpy(@as([*]u8, @ptrCast(d))[0..bytes.len], bytes);
    return result;
}

// ── discoverFiles(roots[]) → Buffer ─────────────────────────────
//
// Walks root paths in Zig, returns a binary blob of paths+sizes.
// Eliminates JS readdirSync/statSync walk entirely.
// Buffer: u32 count, (u16 path_len, u8[] path, u32 size) per entry.

fn napiDiscoverFiles(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 1;
    var argv: [1]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;
    if (argc < 1) {
        _ = n.napi_throw_error(env, null, "discoverFiles(roots[]): 1 arg required");
        return null;
    }

    var root_count: u32 = 0;
    if (n.napi_get_array_length(env, argv[0], &root_count) != n.OK) return null;

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var list: std.ArrayList(FileEntry) = .empty;

    for (0..root_count) |i| {
        var val: n.Value = undefined;
        _ = n.napi_get_element(env, argv[0], @intCast(i), &val);
        var len: usize = 0;
        _ = n.napi_get_value_string_utf8(env, val, null, 0, &len);
        const pbuf = alloc.alloc(u8, len + 1) catch continue;
        var written: usize = 0;
        _ = n.napi_get_value_string_utf8(env, val, pbuf.ptr, len + 1, &written);
        discoverRoot(pbuf[0..written], &list, alloc);
    }

    const serial = serializeFileList(list.items, alloc) orelse return null;
    return napiArrayBufferFrom(env, serial);
}

// ── tagCount() → u32 ────────────────────────────────────────────

fn napiTagCount(env: n.Env, _: n.CallbackInfo) callconv(.c) ?n.Value {
    var result: n.Value = undefined;
    if (n.napi_create_uint32(env, layout.tag_count, &result) != n.OK) return null;
    return result;
}

// ── tagName(index) → string ─────────────────────────────────────

fn napiTagName(env: n.Env, info: n.CallbackInfo) callconv(.c) ?n.Value {
    var argc: usize = 1;
    var argv: [1]n.Value = undefined;
    if (n.napi_get_cb_info(env, info, &argc, &argv, null, null) != n.OK) return null;

    if (argc < 1) {
        _ = n.napi_throw_error(env, null, "tagName(index): 1 arg required");
        return null;
    }

    var index: u32 = 0;
    _ = n.napi_get_value_uint32(env, argv[0], &index);

    const name: [*:0]const u8 = layout.ez_tag_name(@intCast(index));

    var result: n.Value = undefined;
    if (n.napi_create_string_utf8(env, name, n.AUTO_LENGTH, &result) != n.OK) return null;
    return result;
}

// ── bindingKindNames() → string[] ───────────────────────────────

/// Names of es-parser's BindingKind, indexed by the values in the buffer's
/// symbol_kinds section. JS looks its constants up here instead of copying them.
fn napiBindingKindNames(env: n.Env, _: n.CallbackInfo) callconv(.c) ?n.Value {
    var result: n.Value = undefined;
    const kinds = std.enums.values(parser.symbol.BindingKind);
    if (n.napi_create_array_with_length(env, kinds.len, &result) != n.OK) return null;
    for (kinds) |kind| {
        const kind_name = @tagName(kind);
        var name: n.Value = undefined;
        if (n.napi_create_string_utf8(env, kind_name.ptr, kind_name.len, &name) != n.OK) return null;
        if (n.napi_set_element(env, result, @intFromEnum(kind), name) != n.OK) return null;
    }
    return result;
}
