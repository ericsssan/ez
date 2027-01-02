const std = @import("std");
const ColumnIndex = @import("column_index.zig").ColumnIndex;
const Io = std.Io;
const parser_root = @import("es_parser");
const Lexer = parser_root.Lexer;
const parser = @import("es_parser");
const debug = parser_root.debug;
const Token = parser_root.token;
const semantic = parser_root.semantic;
const type_refs = @import("type_refs.zig");
const linter_root = @import("linter/root.zig");
const linter = linter_root.linter;
const FileDiscovery = @import("cli/file_discovery.zig").FileDiscovery;
const ParallelRunner = @import("cli/parallel.zig").ParallelRunner;
const DiagnosticFormatter = @import("cli/diagnostic_formatter.zig").DiagnosticFormatter;
const Diagnostic = @import("es_parser").diagnostic.Diagnostic;
const layout = @import("es_parser").layout;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writerStreaming(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    const project_flag = "--unused-exports";
    const cache_flag = "--unused-exports-cache";
    var manifest: ?[]const u8 = null;
    var project_cache_dir: ?[]const u8 = null;
    var project_arg_count: usize = 0;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, project_flag) or std.mem.startsWith(u8, arg, project_flag ++ "=")) {
            project_arg_count += 1;
            manifest = if (manifest == null and arg.len > project_flag.len + 1) arg[project_flag.len + 1 ..] else "";
        } else if (std.mem.eql(u8, arg, cache_flag) or std.mem.startsWith(u8, arg, cache_flag ++ "=")) {
            project_arg_count += 1;
            project_cache_dir = if (project_cache_dir == null and arg.len > cache_flag.len + 1) arg[cache_flag.len + 1 ..] else "";
        }
    }
    if (project_arg_count != 0) {
        const manifest_path = manifest orelse "";
        const empty_cache_dir = if (project_cache_dir) |path| path.len == 0 else false;
        if (project_arg_count != args.len - 1 or project_arg_count > 2 or manifest_path.len == 0 or
            empty_cache_dir)
        {
            std.debug.print("Usage: ez --unused-exports=<project.json> [--unused-exports-cache=<directory>]\n", .{});
            std.process.exit(2);
        }
        const status = @import("cli/unused_exports.zig").run(allocator, io, manifest_path, project_cache_dir, stdout) catch |err| {
            std.debug.print("ez: unused-export check failed for '{f}': {}\n", .{ lint_output.escaped(manifest_path), err });
            std.process.exit(2);
        };
        try stdout.flush();
        if (status != 0) std.process.exit(status);
        return;
    }

    // ── Parse CLI flags ──────────────────────────────────────
    var file_paths: std.ArrayList([]const u8) = .empty;
    defer file_paths.deinit(init.arena.allocator());
    var dump_tokens = false;
    var dump_ast = true;

    var json_format = false;
    var lint_mode = false;
    var config_path: ?[]const u8 = null;
    var no_config = false;
    var eslint_compat_mode = false;
    var experimental_decorators = false;
    var profile_phases = false;
    var rule_filter: ?[]const u8 = null;

    const usage_exit: u8 = blk: {
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--lint")) break :blk 2;
        }
        break :blk 1;
    };
    var arg_i: usize = 1;
    while (arg_i < args.len) : (arg_i += 1) {
        const arg = args[arg_i];
        if (std.mem.eql(u8, arg, "--dump-tokens")) {
            dump_tokens = true;
            dump_ast = false;
        } else if (std.mem.eql(u8, arg, "--dump-ast")) {
            dump_ast = true;
        } else if (std.mem.eql(u8, arg, "--format=json")) {
            json_format = true;
        } else if (std.mem.eql(u8, arg, "--lint")) {
            lint_mode = true;
            dump_ast = false;
        } else if (std.mem.eql(u8, arg, "--no-config")) {
            no_config = true;
        } else if (std.mem.eql(u8, arg, "--profile-phases")) {
            profile_phases = true;
        } else if (std.mem.eql(u8, arg, "--eslint-compat")) {
            eslint_compat_mode = true;
        } else if (std.mem.eql(u8, arg, "--experimental-decorators")) {
            experimental_decorators = true;
        } else if (std.mem.startsWith(u8, arg, "--config=")) {
            config_path = arg["--config=".len..];
        } else if (std.mem.eql(u8, arg, "--config")) {
            std.debug.print("Use --config=<path> (with =)\n", .{});
            std.process.exit(usage_exit);
        } else if (std.mem.startsWith(u8, arg, "--rule=")) {
            rule_filter = arg["--rule=".len..];
        } else if (std.mem.eql(u8, arg, "--rule")) {
            arg_i += 1;
            if (arg_i >= args.len) {
                std.debug.print("--rule: expected rule name\n", .{});
                std.process.exit(usage_exit);
            }
            rule_filter = args[arg_i];
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try stdout.print(usage_text, .{});
            try stdout.flush();
            return;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            try file_paths.append(init.arena.allocator(), arg);
        } else {
            try stdout.print("Unknown option: {f}\n", .{lint_output.escaped(arg)});
            try stdout.print(usage_text, .{});
            try stdout.flush();
            std.process.exit(usage_exit);
        }
    }

    // ── Lint mode: multi-file support ────────────────────────
    if (lint_mode and config_path != null and (rule_filter != null or no_config)) {
        std.debug.print("ez: --config cannot be combined with --rule or --no-config\n", .{});
        std.process.exit(2);
    }
    if (file_paths.items.len == 0) {
        try stdout.print(usage_text, .{});
        try stdout.flush();
        if (lint_mode) std.process.exit(2);
        return;
    }

    if (lint_mode) {
        // Resolve config once at startup.
        var resolved_config: ?*const Config = null;
        var config_resolver = ConfigResolver.init(allocator);
        defer config_resolver.deinit();

        // --rule: build a config with only the named rule enabled; all others off.
        var single_rule_config: ?Config = null;
        defer if (single_rule_config) |*c| c.deinit();
        if (rule_filter) |name| {
            var cfg = Config.initAllOff(allocator);
            const linter_mod = @import("linter/linter.zig");
            var found = false;
            for (0..linter_root.rules.count) |i| {
                if (std.mem.eql(u8, linter_mod.rule_names[i], name)) {
                    found = true;
                    cfg.rule_severity_table[i] = linter_mod.default_severities[i];
                }
            }
            if (!found) {
                std.debug.print("ez: unknown rule '{f}'\n", .{lint_output.escaped(name)});
                std.process.exit(2);
            }
            single_rule_config = cfg;
            resolved_config = &single_rule_config.?;
        }

        if (!no_config and rule_filter == null) {
            if (config_path) |cp| {
                resolved_config = config_resolver.resolveFromPath(io, cp) catch |err|
                    exitOnConfigError(&config_resolver.report, err);
            } else if (eslint_compat_mode) {
                if (Io.Dir.cwd().readFileAlloc(io, ".eslintrc.json", allocator, Io.Limit.limited(1 * 1024 * 1024))) |content| {
                    defer allocator.free(content);
                    const report = &config_resolver.report;
                    try report.setPath(".eslintrc.json");
                    config_check.check(allocator, content, .eslintrc, report) catch |err|
                        exitOnConfigError(report, err);
                    const heap_cfg = try allocator.create(Config);
                    heap_cfg.* = try eslint_compat.parseEslintConfig(allocator, content);
                    resolved_config = heap_cfg;
                } else |err| switch (err) {
                    error.FileNotFound => if (linter_root.config_resolver.isSymlink(io, ".eslintrc.json")) {
                        std.debug.print("ez: cannot load config '.eslintrc.json': cannot read the file (its link target is missing)\n", .{});
                        std.process.exit(2);
                    },
                    else => {
                        std.debug.print("ez: cannot load config '.eslintrc.json': {s}\n", .{@errorName(err)});
                        std.process.exit(2);
                    },
                }
            } else {
                // Auto-detect ez.config.json from first file path
                const paths_for_resolve = file_paths.items;
                if (paths_for_resolve.len > 0) {
                    resolved_config = config_resolver.resolveForFile(io, paths_for_resolve[0]) catch |err|
                        exitOnConfigError(&config_resolver.report, err);
                }
            }
            for (config_resolver.report.warnings.items) |warning| {
                std.debug.print("ez: warning: {s}: {s}\n", .{ config_resolver.report.path, warning });
            }
        }

        const paths = file_paths.items;
        const single_source = paths.len == 1 and hasJsExtension(paths[0]);
        for (paths) |path| {
            _ = Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
                if (json_format and single_source and err == error.FileNotFound) {
                    try json_diag.writeFileError(stdout, path, "could not read file");
                    try stdout.flush();
                } else {
                    std.debug.print("ez: cannot access path '{f}': {}\n", .{ lint_output.escaped(path), err });
                }
                std.process.exit(2);
            };
        }

        // Discover files.
        var discovery = FileDiscovery.init(allocator);
        defer discovery.deinit();
        discovery.config = resolved_config;
        discovery.use_nearest_config = !no_config and rule_filter == null and config_path == null and !eslint_compat_mode;

        for (paths) |path| {
            discovery.addPath(io, path) catch |err| switch (err) {
                error.DirectoryIgnored => {
                    std.debug.print("ez: all files in '{f}' are ignored\n", .{lint_output.escaped(path)});
                    std.process.exit(2);
                },
                else => return err,
            };
        }

        discovery.sortFiles();
        const files = discovery.getFiles();

        // For a single explicit file, use the fast path.
        if (single_source and files.len == 1 and std.mem.eql(u8, files[0], paths[0])) {
            const error_count = try lintSingleFile(allocator, io, paths[0], resolved_config, experimental_decorators, json_format, stdout);
            return exitOnLintErrors(error_count);
        }

        // Multi-file / directory mode: lint in parallel.
        if (files.len == 0 and discovery.problems.items.len == 0) {
            if (json_format) {
                try stdout.writeAll("[]\n");
                try stdout.flush();
                return;
            }
            try stdout.print("ez: no source files found\n", .{});
            try stdout.flush();
            return;
        }

        // Lint all files in parallel.
        var runner = ParallelRunner.init(allocator);
        defer runner.deinit();
        runner.config = resolved_config;
        runner.experimental_decorators = experimental_decorators;
        runner.profile_phases = profile_phases;
        runner.json_output = json_format;
        for (discovery.problems.items) |problem| {
            if (problem.err) |err| runner.appendUnreadable("directory", problem.path, err) else runner.appendFileProblem(problem.path, .warning, problem.message);
        }
        // Strategy override for benchmarking: EZ_STRATEGY=pool|pool2 (default = static).
        const parallel_pool_mod = @import("cli/parallel_pool.zig");
        const strat_c = std.c.getenv("EZ_STRATEGY");
        const strat: []const u8 = if (strat_c) |p| std.mem.span(p) else "";
        if (std.mem.eql(u8, strat, "pool")) {
            try parallel_pool_mod.lintFilesPooled(&runner, io, files);
        } else if (std.mem.eql(u8, strat, "pool2")) {
            try parallel_pool_mod.lintFilesPooledV2(&runner, io, files);
        } else {
            try runner.lintFiles(io, files);
        }
        runner.sortResults();
        if (profile_phases) runner.printTimings();

        // Output results.
        const results = runner.results.items;
        const total_errors = runner.totalErrors();
        const total_warnings = runner.totalWarnings();
        if (json_format) {
            const outputs = try allocator.alloc(json_diag.Output, results.len);
            defer allocator.free(outputs);
            for (results, outputs) |res, *o| o.* = .{ .file_path = res.file_path, .text = res.output, .is_json = res.output_is_json, .severity = if (res.error_count == 0) .warning else .@"error" };
            try json_diag.writeArray(outputs, stdout);
        } else try DiagnosticFormatter.formatResults(results, stdout);

        if (!json_format) try DiagnosticFormatter.formatSummary(
            total_errors,
            total_warnings,
            @intCast(files.len),
            stdout,
        );
        try stdout.flush();

        return exitOnLintErrors(total_errors);
    }

    // ── Single-file modes (dump-tokens, dump-ast) ────────────
    // These modes only support a single file.
    const file_path = file_paths.items[0];

    // ── Read source file ─────────────────────────────────────
    const source = Io.Dir.cwd().readFileAlloc(
        io,
        file_path,
        allocator,
        Io.Limit.limited(10 * 1024 * 1024),
    ) catch |err| {
        std.debug.print("Error reading file '{f}': {}\n", .{ lint_output.escaped(file_path), err });
        std.process.exit(1);
    };
    defer allocator.free(source);

    var resolver = ConfigResolver.init(allocator);
    defer resolver.deinit();
    resolver.report.lint = false;
    const config = if (no_config) null else if (config_path) |cp|
        resolver.resolveFromPath(io, cp) catch |err| exitOnConfigError(&resolver.report, err)
    else
        resolver.resolveForFile(io, file_path) catch |err| exitOnConfigError(&resolver.report, err);
    const parse_options = parseOptionsForFile(file_path, if (config) |cfg| cfg.language_options else null, experimental_decorators);

    // ── Dump tokens mode ─────────────────────────────────────
    if (dump_tokens) {
        var lex_result = try Lexer.tokenizeWithOptions(allocator, source, parse_options.language, parse_options.is_module);
        defer lex_result.deinit(allocator);
        const tok_tags = lex_result.tokens.items(.tag);
        const tok_starts = lex_result.tokens.items(.start);
        for (tok_tags, tok_starts) |tag, start| {
            const text = tag.lexeme() orelse blk: {
                var end = start;
                while (end < source.len and isTokenChar(source[end])) end += 1;
                if (end == start and start < source.len) end = start + 1;
                break :blk source[start..end];
            };
            try stdout.print("{d:>6} {s:<30} ", .{ start, @tagName(tag) });
            // JSX text can start with a line break.
            if (text.len == 1 and std.ascii.isControl(text[0])) {
                try stdout.print("{f}\n", .{lint_output.escaped(text)});
            } else try stdout.print("{s}\n", .{text});
        }
        try stdout.flush();
        return;
    }

    // ── Dump AST mode (default) ──────────────────────────────
    if (dump_ast) {
        var lex = try Lexer.tokenizeWithOptions(allocator, source, parse_options.language, parse_options.is_module);
        defer lex.deinit(allocator);

        var tree = try parseSource(allocator, source, lex.tokens.slice(), parse_options);
        defer tree.deinit(allocator);

        const line_starts = try parser.span.computeLineStarts(allocator, source);
        defer allocator.free(line_starts);
        var positions = ColumnIndex.init(allocator, source, line_starts);
        defer positions.deinit();

        if (tree.errors.len > 0) {
            var stderr_buf: [4096]u8 = undefined;
            var stderr_writer = Io.File.stderr().writerStreaming(io, &stderr_buf);
            const diagnostic_writer = if (json_format) &stderr_writer.interface else stdout;
            for (tree.errors) |err| {
                try lint_output.writeParseError(diagnostic_writer, &err, positions.locate(err.span.start), file_path);
            }
            if (json_format) try diagnostic_writer.flush();
        }

        if (!json_format) {
            try debug.dumpAst(&tree, stdout);
        } else {
            try writeParseErrorsJson(tree.errors, &positions, file_path, stdout);
        }
        try stdout.flush();
    }
}

/// A config that cannot be used ends the run, so that it never passes with
/// rules other than the ones asked for.
fn exitOnConfigError(report: *const config_check.Report, err: anyerror) noreturn {
    std.debug.print("ez: cannot load config '{s}': {s}\n", .{ report.path, report.failure orelse @errorName(err) });
    std.process.exit(2);
}

/// The exit code of every lint run. Parse errors and unreadable files count as
/// errors, as in the summary line.
fn exitOnLintErrors(error_count: u32) void {
    if (error_count > 0) std.process.exit(1);
}

// ── Parse-error output ───────────────────────────────────────────
/// Write parse errors as a JSON array for `--format=json` in AST mode.
fn writeParseErrorsJson(
    errors: []const Diagnostic,
    positions: *ColumnIndex,
    file_path: []const u8,
    writer: *Io.Writer,
) !void {
    try writer.writeAll("[");
    for (errors, 0..) |err, i| {
        if (i > 0) try writer.writeAll(",");
        const loc = positions.locate(err.span.start);
        try writer.writeAll("{\"severity\":");
        try json_diag.writeString(writer, @tagName(err.severity));
        try writer.writeAll(",\"message\":");
        try json_diag.writeString(writer, err.message);
        try writer.writeAll(",\"file\":");
        try json_diag.writeString(writer, file_path);
        try writer.print(",\"line\":{d},\"column\":{d},\"offset\":{d}}}", .{
            loc.line + 1, loc.column + 1, err.span.start,
        });
    }
    try writer.writeAll("]\n");
}

// ── Single-file lint fast path ───────────────────────────────────

/// Lint a single file using the direct pipeline (no parallelism overhead).
/// Returns the number of errors, including parse errors.
fn lintSingleFile(
    allocator: std.mem.Allocator,
    io: Io,
    file_path: []const u8,
    config: ?*const Config,
    experimental_decorators: bool,
    json_format: bool,
    stdout: anytype,
) !u32 {
    const source = Io.Dir.cwd().readFileAlloc(
        io,
        file_path,
        allocator,
        Io.Limit.limited(10 * 1024 * 1024),
    ) catch |err| {
        if (json_format) {
            try json_diag.writeFileError(stdout, file_path, "could not read file");
            try stdout.flush();
        }
        ParallelRunner.printReadError("file", file_path, err);
        return 1;
    };
    defer allocator.free(source);

    const parse_options = parseOptionsForFile(file_path, if (config) |cfg| cfg.language_options else null, experimental_decorators);
    const lang = parse_options.language;
    var lex_result = try Lexer.tokenizeWithOptions(allocator, source, lang, parse_options.is_module);
    defer lex_result.deinit(allocator);
    var tokens = lex_result.tokens;

    var tree = try parseSource(allocator, source, tokens.slice(), parse_options);
    defer tree.deinit(allocator);

    const line_starts = try parser.span.computeLineStarts(allocator, source);
    defer allocator.free(line_starts);
    var positions = ColumnIndex.init(allocator, source, line_starts);
    defer positions.deinit();

    if (json_format) try stdout.writeAll("[");
    var json_count: usize = 0;
    for (tree.errors) |err| {
        if (json_format) {
            const loc = positions.locate(err.span.start);
            try stdout.writeAll(if (json_count > 0) ",\n  " else "\n  ");
            json_count += 1;
            try json_diag.writeDiagnostic(stdout, file_path, loc.line + 1, loc.column + 1, @tagName(err.severity), null, err.message);
        } else try lint_output.writeParseError(stdout, &err, positions.locate(err.span.start), file_path);
    }

    var sem_result = try semantic.SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{
        .build_parents = true,
        .build_ref_ranges = linter.configNeedsRefRanges(config),
    });
    defer sem_result.deinit(allocator);
    try type_refs.rebind(allocator, &tree, &sem_result);

    const raw_diagnostics = try linter.lintFile(allocator, &tree, &sem_result, config, lang, .{
        .commonjs = isCommonJs(file_path, if (config) |cfg| cfg.language_options else null),
        .comments = .{ .starts = lex_result.comment_starts, .ends = lex_result.comment_ends, .kinds = lex_result.comment_kinds },
    });

    // Apply inline disable filtering.  Reuse the lexer's comment list instead
    // of re-scanning the source.
    var disables = InlineDisables.parseFromComments(
        allocator,
        source,
        lex_result.comment_starts,
        lex_result.comment_ends,
        lex_result.comment_kinds,
        &tree,
    ) catch InlineDisables.empty();
    defer disables.deinit();
    const lint_diagnostics = try linter.filterByInlineDisables(allocator, raw_diagnostics, &disables, line_starts, source);
    defer {
        for (lint_diagnostics) |diag| linter.freeDiagnosticMessageData(allocator, diag);
        allocator.free(lint_diagnostics);
    }

    for (lint_diagnostics) |*diag| {
        if (json_format) {
            try stdout.writeAll(if (json_count > 0) ",\n  " else "\n  ");
            json_count += 1;
        }
        try lint_output.write(stdout, diag, positions.locate(diag.span.start), file_path, json_format);
        if (!json_format) try stdout.writeByte('\n');
    }
    if (json_format) try stdout.writeAll(if (json_count > 0) "\n]\n" else "]\n");
    try stdout.flush();

    var error_count = lint_output.countParseProblems(tree.errors).errors;
    for (lint_diagnostics) |diag| {
        if (diag.severity == .@"error") error_count += 1;
    }
    return error_count;
}

// ── Helpers ──────────────────────────────────────────────────────

const json_diag = @import("cli/json_diag.zig");
const lint_output = @import("cli/lint_output.zig");
const hasJsExtension = @import("cli/file_discovery.zig").hasJsExtension;

const parseOptionsForFile = @import("cli/file_discovery.zig").parseOptionsForFile;
const parseSource = @import("cli/file_discovery.zig").parseSource;
const isCommonJs = @import("cli/file_discovery.zig").isCommonJs;
const isTokenChar = Token.isIdentChar;
const Config = linter_root.config.Config;
const ConfigResolver = linter_root.config_resolver.ConfigResolver;
const InlineDisables = linter_root.inline_disable.InlineDisables;
const eslint_compat = linter_root.eslint_compat;
const config_check = linter_root.config_check;

const usage_text =
    \\Usage: ez [options] <file|directory>...
    \\       ez --unused-exports=<project.json> [--unused-exports-cache=<directory>]
    \\
    \\Options:
    \\  --lint             Run lint rules
    \\  --rule <name>      Run only this rule (overrides config)
    \\  --config=<path>    Path to ez.config.json
    \\  --no-config        Disable config file loading (all rules on)
    \\  --eslint-compat    Read .eslintrc.json and map rules
    \\  --experimental-decorators  Enable legacy TypeScript decorator syntax
    \\  --dump-tokens      Tokenize and print tokens
    \\  --dump-ast         Parse and print AST (default)
    \\  --format=json      Output diagnostics as JSON
    \\  --help, -h         Show this help
    \\
    \\When --lint is used with directories, all .js/.mjs/.cjs/.ts/.mts/.cts/.tsx/.jsx
    \\files outside node_modules and .git are found recursively and linted in parallel.
    \\
    \\Configuration: Place ez.config.json in your project root.
    \\Inline disable: // ez-disable-next-line [rule-name]
    \\ESLint comments are honoured too: eslint-disable, eslint-enable,
    \\eslint-disable-line, eslint-disable-next-line and /* eslint rule: off */.
    \\
;
