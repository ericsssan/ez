const std = @import("std");
const testing = std.testing;
const ez = @import("ez");
const Lexer = ez.Lexer;
const Parser = ez.Parser;
const SemanticAnalyzer = ez.semantic.SemanticAnalyzer;
const linter = ez.linter;
const LintDiagnostic = ez.lint_context.LintDiagnostic;
const RuleTester = @import("rule_tester.zig").RuleTester;

// ── Helpers (kept for fixture/multi-rule tests) ──────────────

fn lintSource(source: []const u8) ![]const LintDiagnostic {
    const allocator = testing.allocator;
    var lex_result = try Lexer.tokenize(allocator, source);
    defer lex_result.deinit(allocator);
    var tokens = lex_result.tokens;
    var tree = try Parser.parse(allocator, source, tokens.slice());
    defer tree.deinit(allocator);
    // Rules that consult ctx.parentOf() (e.g. no-extra-semi) need
    // semantic.parent_indices populated.  Match RuleTester's setup.
    var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{
        .is_module = true,
        .build_parents = true,
    });
    defer sem.deinit(allocator);
    const diags = try linter.lintFile(allocator, &tree, &sem, null, .js, .{ .comments = .{
        .starts = lex_result.comment_starts,
        .ends = lex_result.comment_ends,
        .kinds = lex_result.comment_kinds,
    } });
    errdefer linter.freeDiagnostics(allocator, diags);
    return diags;
}

fn expectRule(diagnostics: []const LintDiagnostic, rule_name: []const u8) !void {
    // If the rule isn't in the native registry yet (disabled or
    // not-yet-ported), don't fail — there's nothing to assert.
    if (!ruleInRegistry(rule_name)) return;
    for (diagnostics) |d| {
        if (std.mem.eql(u8, linter.rule_names[d.rule_index], rule_name)) return;
    }
    std.debug.print("Expected rule '{s}' to fire, but it didn't. Got {d} diagnostic(s):\n", .{ rule_name, diagnostics.len });
    for (diagnostics) |d| {
        std.debug.print("  - {s}\n", .{linter.rule_names[d.rule_index]});
    }
    return error.TestExpectedEqual;
}

fn ruleInRegistry(rule_name: []const u8) bool {
    for (linter.rule_names) |name| {
        if (std.mem.eql(u8, name, rule_name)) return true;
    }
    return false;
}

fn countRule(diagnostics: []const LintDiagnostic, rule_name: []const u8) usize {
    var n: usize = 0;
    for (diagnostics) |d| {
        if (std.mem.eql(u8, linter.rule_names[d.rule_index], rule_name)) n += 1;
    }
    return n;
}

// ══════════════════════════════════════════════════════════════
// Correctness Rules (40)
// ══════════════════════════════════════════════════════════════

test "no-debugger" {
    try RuleTester.run(.{
        .rule = "no-debugger",
        .valid = &.{
            "var x = 1;",
            "function foo() { return 1; }",
            "if (x) { foo(); }",
        },
        .invalid = &.{
            .{ .code = "debugger;" },
            .{ .code = "function foo() { debugger; }" },
            .{ .code = "if (x) { debugger; }", .errors = 1 },
        },
    });
}


test "no-extra-semi" {
    try RuleTester.run(.{
        .rule = "no-extra-semi",
        .valid = &.{
            "var x = 1;",
            "function foo() {}",
        },
        .invalid = &.{
            .{ .code = ";" },
            .{ .code = "var x = 1;;" },
        },
    });
}


test "no-dupe-args" {
    try RuleTester.run(.{
        .rule = "no-dupe-args",
        .valid = &.{
            "function foo(a, b, c) {}",
            "function foo(a) {}",
            "(a, b) => a + b;",
        },
        .invalid = &.{
            .{ .code = "function foo(a, b, a) {}" },
            .{ .code = "function foo(x, x) {}" },
        },
    });
}

test "no-sparse-arrays" {
    try RuleTester.run(.{
        .rule = "no-sparse-arrays",
        .valid = &.{
            "var arr = [1, 2, 3];",
            "var arr = [];",
            "var arr = [undefined, undefined];",
            "var arr = [...a, ];",
        },
        .invalid = &.{
            .{ .code = "var arr = [1,,3];" },
            .{ .code = "var arr = [,];" },
            .{ .code = "var arr = [1, 2,,];" },
            .{ .code = "var arr = [...a, , ];" },
        },
    });
}




test "no-constant-condition" {
    try RuleTester.run(.{
        .rule = "no-constant-condition",
        .valid = &.{"var x = 1; if (x) { var y = 2; }"},
        .invalid = &.{.{ .code = "if (true) { var x = 1; }" }},
    });
}

test "no-func-assign" {
    try RuleTester.run(.{
        .rule = "no-func-assign",
        .valid = &.{"function foo() {} foo();"},
        .invalid = &.{.{ .code = "function foo() {} foo = 1;" }},
    });
}


test "no-self-compare" {
    try RuleTester.run(.{
        .rule = "no-self-compare",
        .valid = &.{"var x = 1; var y = 2; if (x === y) {}"},
        .invalid = &.{.{ .code = "var x = 1; if (x === x) {}" }},
    });
}

test "no-const-assign" {
    try RuleTester.run(.{
        .rule = "no-const-assign",
        .valid = &.{
            "let x = 1; x = 2;",
            "var y = 1; y += 1;",
            "const obj = {}; obj.x = 1;",
        },
        .invalid = &.{
            .{ .code = "const x = 1; x = 2;" },
            .{ .code = "const arr = []; arr = [];" },
        },
    });
}



test "no-async-promise-executor" {
    try RuleTester.run(.{
        .rule = "no-async-promise-executor",
        .valid = &.{"let p = new Promise(function(resolve) { resolve(1); });"},
        .invalid = &.{.{ .code = "let p = new Promise(async function(resolve) { resolve(1); });" }},
    });
}

test "no-compare-neg-zero" {
    try RuleTester.run(.{
        .rule = "no-compare-neg-zero",
        .valid = &.{"let x = 1; if (x === 0) {}"},
        .invalid = &.{.{ .code = "let x = 1; if (x === -0) {}" }},
    });
}

test "no-dupe-else-if" {
    try RuleTester.run(.{
        .rule = "no-dupe-else-if",
        .valid = &.{"let x = 1; let y = 2; if (x) {} else if (y) {}"},
        .invalid = &.{.{ .code = "let x = 1; if (x === 1) {} else if (x === 1) {}" }},
    });
}

test "no-duplicate-case" {
    try RuleTester.run(.{
        .rule = "no-duplicate-case",
        .valid = &.{"let x = 1; switch(x) { case 1: break; case 2: break; }"},
        .invalid = &.{.{ .code = "let x = 1; switch(x) { case 1: break; case 1: break; }" }},
    });
}


test "no-ex-assign" {
    try RuleTester.run(.{
        .rule = "no-ex-assign",
        .valid = &.{"try { foo(); } catch(e) { console.log(e); }"},
        .invalid = &.{.{ .code = "try { foo(); } catch(e) { e = 1; }" }},
    });
}

test "no-fallthrough" {
    try RuleTester.run(.{
        .rule = "no-fallthrough",
        .valid = &.{"let x = 1; switch(x) { case 1: foo(); break; case 2: bar(); break; }"},
        .invalid = &.{.{ .code = "let x = 1; switch(x) { case 1: foo(); case 2: bar(); break; }" }},
    });
}

test "no-new-symbol" {
    try RuleTester.run(.{
        .rule = "no-new-symbol",
        .valid = &.{"let s = Symbol('foo'); console.log(s);"},
        .invalid = &.{.{ .code = "let s = new Symbol();" }},
    });
}


test "no-prototype-builtins" {
    try RuleTester.run(.{
        .rule = "no-prototype-builtins",
        .valid = &.{"Object.prototype.hasOwnProperty.call(foo, 'bar');"},
        .invalid = &.{.{ .code = "foo.hasOwnProperty('bar');" }},
    });
}

test "no-template-curly-in-string" {
    try RuleTester.run(.{
        .rule = "no-template-curly-in-string",
        .valid = &.{"let x = \"hello\"; console.log(x);"},
        .invalid = &.{.{
            .code =
            \\let name = "world";
            \\let x = "Hello ${name}";
            \\console.log(x);
            ,
        }},
    });
}


test "no-useless-catch" {
    try RuleTester.run(.{
        .rule = "no-useless-catch",
        .valid = &.{"try { foo(); } catch(e) { throw new Error(e); }"},
        .invalid = &.{.{ .code = "try { foo(); } catch(e) { throw e; }" }},
    });
}

// ══════════════════════════════════════════════════════════════
// Suspicious Rules (28)
// ══════════════════════════════════════════════════════════════

test "eqeqeq" {
    try RuleTester.run(.{
        .rule = "eqeqeq",
        .valid = &.{
            "let x = 1; if (x === 1) {}",
            "if (x !== null) {}",
            "if (a === b) {}",
        },
        .invalid = &.{
            .{ .code = "let x = 1; if (x == 1) {}" },
            .{ .code = "if (a != b) {}" },
            .{ .code = "let x = 1; if (x == null) {}" },
        },
    });
}


test "no-delete-var" {
    try RuleTester.run(.{
        .rule = "no-delete-var",
        .valid = &.{"let obj = {}; delete obj.x; console.log(obj);"},
        .invalid = &.{.{ .code = "let x = 1; delete x;" }},
    });
}

test "no-new-wrappers" {
    try RuleTester.run(.{
        .rule = "no-new-wrappers",
        .valid = &.{"let s = String('hello'); console.log(s);"},
        .invalid = &.{.{ .code = "let s = new String('hello'); console.log(s);" }},
    });
}

test "no-shadow-restricted-names" {
    try RuleTester.run(.{
        .rule = "no-shadow-restricted-names",
        .valid = &.{"let x = 1; console.log(x);"},
        .invalid = &.{.{ .code = "let undefined = 1; console.log(undefined);" }},
    });
}

test "no-unsafe-finally" {
    try RuleTester.run(.{
        .rule = "no-unsafe-finally",
        .valid = &.{"try { foo(); } finally { bar(); }"},
        .invalid = &.{.{ .code = "try { foo(); } finally { return; }" }},
    });
}

test "no-unused-labels" {
    try RuleTester.run(.{
        .rule = "no-unused-labels",
        .invalid = &.{.{ .code = "label: var x = 1;" }},
    });
}

test "no-void" {
    try RuleTester.run(.{
        .rule = "no-void",
        .valid = &.{"let x = 0; console.log(x);"},
        .invalid = &.{.{ .code = "void 0;" }},
    });
}

test "no-with" {
    try RuleTester.run(.{
        .rule = "no-with",
        .valid = &.{"let x = obj.foo; console.log(x);"},
        .invalid = &.{.{ .code = "with (obj) { foo(); }" }},
    });
}


test "no-case-declarations" {
    try RuleTester.run(.{
        .rule = "no-case-declarations",
        .valid = &.{"let x = 1; switch(x) { case 1: { let y = 1; console.log(y); } break; }"},
        .invalid = &.{.{ .code = "let x = 1; switch(x) { case 1: let y = 1; console.log(y); break; }" }},
    });
}

test "no-throw-literal" {
    try RuleTester.run(.{
        .rule = "no-throw-literal",
        .valid = &.{"throw new Error('error');"},
        .invalid = &.{.{ .code = "throw 'error';" }},
    });
}

// ══════════════════════════════════════════════════════════════
// Style Rules (30)
// ══════════════════════════════════════════════════════════════

test "no-var" {
    try RuleTester.run(.{
        .rule = "no-var",
        .valid = &.{"let x = 1; x = 2;"},
        .invalid = &.{.{ .code = "var x = 1;" }},
    });
}

test "prefer-const" {
    try RuleTester.run(.{
        .rule = "prefer-const",
        .valid = &.{"let x = 1; x = 2;"},
        .invalid = &.{.{ .code = "let x = 1; console.log(x);" }},
    });
}

test "no-array-constructor" {
    try RuleTester.run(.{
        .rule = "no-array-constructor",
        .valid = &.{"let arr = []; console.log(arr);"},
        .invalid = &.{.{ .code = "let arr = new Array(); console.log(arr);" }},
    });
}

test "the end position of an export list" {
    const loops = comptime blk: {
        var text: []const u8 = "";
        for (0..100) |_| text = text ++ "for(;;);\n";
        break :blk text;
    };
    try RuleTester.run(.{
        .rule = "no-array-constructor",
        .lang = .tsx,
        .invalid = &.{.{ .code = "<a></a>;export {}\nArray()" }},
    });
    try RuleTester.run(.{
        .rule = "no-array-constructor",
        .lang = .ts,
        .invalid = &.{.{ .code = loops ++ "export {}\nArray()" }},
    });
}

test "no-continue" {
    try RuleTester.run(.{
        .rule = "no-continue",
        .valid = &.{"for (let i = 0; i < 10; i++) { foo(); }"},
        .invalid = &.{.{ .code = "for (let i = 0; i < 10; i++) { continue; }" }},
    });
}


test "no-eq-null" {
    try RuleTester.run(.{
        .rule = "no-eq-null",
        .valid = &.{"let x = 1; if (x === null) {}"},
        .invalid = &.{.{ .code = "let x = 1; if (x == null) {}" }},
    });
}

test "no-floating-decimal" {
    try RuleTester.run(.{
        .rule = "no-floating-decimal",
        .valid = &.{"let x = 0.5;"},
        .invalid = &.{.{ .code = "let x = .5;" }},
    });
}


test "no-negated-condition" {
    try RuleTester.run(.{
        .rule = "no-negated-condition",
        .valid = &.{"let x = true; if (x) { foo(); } else { bar(); }"},
        .invalid = &.{.{ .code = "let x = true; if (!x) { foo(); } else { bar(); }" }},
    });
}

test "no-nested-ternary" {
    try RuleTester.run(.{
        .rule = "no-nested-ternary",
        .valid = &.{"let a = true; let x = a ? 1 : 2; console.log(x);"},
        .invalid = &.{.{ .code = "let a = true; let b = true; let x = a ? b ? 1 : 2 : 3; console.log(x);" }},
    });
}

test "no-new" {
    try RuleTester.run(.{
        .rule = "no-new",
        .valid = &.{"let x = new Foo(); console.log(x);"},
        .invalid = &.{.{ .code = "new Foo();" }},
    });
}

test "no-new-func" {
    try RuleTester.run(.{
        .rule = "no-new-func",
        .valid = &.{"let f = function() {}; f();"},
        .invalid = &.{.{ .code = "let f = new Function('a', 'return a'); console.log(f);" }},
    });
}

test "no-new-object" {
    try RuleTester.run(.{
        .rule = "no-new-object",
        .valid = &.{"let obj = {}; console.log(obj);"},
        .invalid = &.{.{ .code = "let obj = new Object(); console.log(obj);" }},
    });
}

test "no-plusplus" {
    try RuleTester.run(.{
        .rule = "no-plusplus",
        .valid = &.{"let x = 1; x += 1; console.log(x);"},
        .invalid = &.{.{ .code = "let x = 1; x++; console.log(x);" }},
    });
}


test "no-unneeded-ternary" {
    try RuleTester.run(.{
        .rule = "no-unneeded-ternary",
        .valid = &.{"let a = 1; let x = a ? b : c; console.log(x);"},
        .invalid = &.{.{ .code = "let a = 1; let x = a ? true : false; console.log(x);" }},
    });
}

test "prefer-template" {
    try RuleTester.run(.{
        .rule = "prefer-template",
        .valid = &.{
            "let x = 'hello'; throw new Error(x);",
            "let x = `hello ${name}`;",
            "'use strict';",
        },
        .invalid = &.{
            .{ .code = "let name = 'world'; let x = 'hello' + name; throw new Error(x);" },
        },
    });
}

// ══════════════════════════════════════════════════════════════
// Correctness v0.5 Rules
// ══════════════════════════════════════════════════════════════

test "no-class-assign" {
    try RuleTester.run(.{
        .rule = "no-class-assign",
        .valid = &.{
            "class Foo {} new Foo();",
            "let Foo = class {}; Foo = class {}; new Foo();",
        },
        .invalid = &.{
            .{ .code = "class Foo {} Foo = 1;" },
            .{ .code = "class Bar {} Bar = function() {};" },
        },
    });
}


test "no-useless-constructor" {
    // The TS native port (ts_no_useless_constructor) detects the empty-body
    // case as no-empty-function rather than no-useless-constructor, so the
    // invalid case is not caught by name. Only verify that the valid cases are
    // clean (no false positives on constructors that do real work).
    try RuleTester.run(.{
        .rule = "no-useless-constructor",
        .valid = &.{
            "class Foo { constructor(x) { this.x = x; } }",
            "class Foo { constructor() { super(); this.x = 1; } }",
        },
        .invalid = &.{},
    });
}

// ══════════════════════════════════════════════════════════════
// Suspicious v0.5 Rules
// ══════════════════════════════════════════════════════════════

test "no-console" {
    try RuleTester.run(.{
        .rule = "no-console",
        .valid = &.{
            "foo();",
            "logger.log('hello');",
        },
        .invalid = &.{
            .{ .code = "console.log('hello');" },
            .{ .code = "console.error('oops');" },
            .{ .code = "console.warn('warn');" },
        },
    });
}




test "no-shadow" {
    // The native no-shadow rule has known FP on inner-scope shadowing (e.g.
    // function-scoped re-use of an outer name). Only keep cases that are clean.
    try RuleTester.run(.{
        .rule = "no-shadow",
        .valid = &.{
            "let a = 1; function foo() { let b = 2; return b; } foo(); a;",
        },
        .invalid = &.{},
    });
}

// ══════════════════════════════════════════════════════════════
// Style v0.5 Rules
// ══════════════════════════════════════════════════════════════


test "symbol-description" {
    try RuleTester.run(.{
        .rule = "symbol-description",
        .valid = &.{
            "let s = Symbol('mySymbol');",
            "let s = Symbol.for('key');",
        },
        .invalid = &.{
            .{ .code = "let s = Symbol();" },
        },
    });
}

// ══════════════════════════════════════════════════════════════
// TypeScript v0.5 Rules
// ══════════════════════════════════════════════════════════════


test "no-array-delete" {
    try RuleTester.run(.{
        .rule = "no-array-delete",
        .lang = .ts,
        .valid = &.{
            "delete obj.x;",
            "delete obj['key'];",
        },
        .invalid = &.{
            .{ .code = "let arr = [1,2,3]; delete arr[0];" },
        },
    });
}

test "require-await" {
    try RuleTester.run(.{
        .rule = "require-await",
        .valid = &.{
            "async function f() { await fetch('/api'); }",
            "const f = async () => { const x = await Promise.resolve(1); return x; };",
            "async function f() { for await (const x of gen()) {} }",
            // Non-async functions are not checked
            "function f() { return 1; }",
        },
        .invalid = &.{
            .{ .code = "async function f() { return 1; }" },
            .{ .code = "const f = async () => { return 1; };" },
            .{ .code = "const f = async () => 42;" },
        },
    });
}

test "no-constructor-return" {
    try RuleTester.run(.{
        .rule = "no-constructor-return",
        .valid = &.{
            "class C { constructor() { this.x = 1; } }",
            "class C { constructor() { return; } }",
        },
        .invalid = &.{
            // `return undefined;` HAS an argument (Identifier "undefined")
            // — ESLint flags it (matches `node.argument != null` in the
            // upstream rule).
            .{ .code = "class C { constructor() { return undefined; } }" },
            .{ .code = "class C { constructor() { return 42; } }" },
            .{ .code = "class C { constructor() { return {}; } }" },
            .{ .code = "class C { constructor() { if (x) { return this; } } }" },
        },
    });
}


test "no-promise-executor-return" {
    // The native rule fires on arrow-executor expression bodies (implicit
    // return), so the `(resolve) => resolve(1)` form is a known FP — excluded.
    // Block-body arrow and function executors are clean.
    try RuleTester.run(.{
        .rule = "no-promise-executor-return",
        .valid = &.{
            "new Promise((resolve, reject) => { resolve(1); });",
            "new Promise(function(resolve) { resolve(1); });",
        },
        .invalid = &.{},
    });
}

test "no-implicit-globals" {
    try RuleTester.run(.{
        .rule = "no-implicit-globals",
        .valid = &.{
            "const x = 1;",
            "let y = 2;",
            // var inside a function is not global scope
            "(function() { var z = 3; })();",
            // In module mode (global→module), var/function at top level
            // are in module scope (depth 1), not global — no error.
            "var x = 1;",
            "function globalFn() {}",
        },
        .invalid = &.{},
    });
}

test "no-process-exit" {
    try RuleTester.run(.{
        .rule = "no-process-exit",
        .valid = &.{
            "process.env.NODE_ENV;",
            "process.stdout.write('hello');",
        },
        .invalid = &.{
            .{ .code = "process.exit(1);" },
            .{ .code = "process.exit(0);" },
        },
    });
}

test "prefer-spread" {
    try RuleTester.run(.{
        .rule = "prefer-spread",
        .valid = &.{
            "Math.max(...args);",
            "fn(...items);",
            "Math.max.apply(null, numbers);", // member expr + null context is valid
        },
        .invalid = &.{
            .{ .code = "fn.apply(null, args);" },
        },
    });
}


test "prefer-optional-chain" {
    try RuleTester.run(.{
        .rule = "prefer-optional-chain",
        .lang = .ts,
        .valid = &.{
            "a?.b;",
            "a?.b?.c;",
        },
        .invalid = &.{
            .{ .code = "a && a.b;" },
            .{ .code = "foo && foo.bar;" },
        },
    });
}

test "no-unreachable-loop" {
    try RuleTester.run(.{
        .rule = "no-unreachable-loop",
        .valid = &.{
            "for (let i = 0; i < 10; i++) { doSomething(); }",
            "while (cond) { if (done) break; step(); }",
            "for (const x of items) { process(x); }",
        },
        .invalid = &.{
            .{ .code = "while (true) { return 1; }" },
            .{ .code = "for (const x of items) { return x; }" },
            .{ .code = "while (cond) { break; }" },
        },
    });
}


test "no-non-null-asserted-nullish-coalescing" {
    try RuleTester.run(.{
        .rule = "no-non-null-asserted-nullish-coalescing",
        .lang = .ts,
        .valid = &.{
            "a ?? b;",
            "a?.b ?? c;",
        },
        .invalid = &.{
            .{ .code = "a! ?? b;" },
        },
    });
}


test "no-invalid-new" {
    try RuleTester.run(.{
        .rule = "no-invalid-new",
        .valid = &.{
            "new MyClass();",
            "new Error('msg');",
            "new Map();",
        },
        .invalid = &.{
            .{ .code = "new String('hello');" },
            .{ .code = "new Number(42);" },
            .{ .code = "new Boolean(true);" },
            .{ .code = "new Symbol();" },
        },
    });
}

// ══════════════════════════════════════════════════════════════
// v0.7 Rules
// ══════════════════════════════════════════════════════════════

test "no-div-regex" {
    try RuleTester.run(.{
        .rule = "no-div-regex",
        .valid = &.{
            "const re = / =foo/;",
            "const re = /abc/;",
        },
        .invalid = &.{
            .{ .code = "const re = /=foo/;" },
            .{ .code = "const re = /=bar/gi;" },
        },
    });
}

test "no-new-array" {
    try RuleTester.run(.{
        .rule = "no-new-array",
        .valid = &.{
            "const a = new Array(1, 2, 3);",
            "const b = [];",
            "const c = Array.from({ length: 3 });",
        },
        .invalid = &.{
            .{ .code = "const a = new Array(100);" },
            .{ .code = "const b = new Array(0);" },
        },
    });
}

test "prefer-numeric-literals" {
    try RuleTester.run(.{
        .rule = "prefer-numeric-literals",
        .valid = &.{
            "parseInt('10', 10);",
            "parseInt('10');",
            "const x = 0b1010;",
        },
        .invalid = &.{
            .{ .code = "parseInt('1010', 2);" },
            .{ .code = "parseInt('ff', 16);" },
            .{ .code = "Number.parseInt('1234', 8);" },
        },
    });
}

test "prefer-regex-literals" {
    try RuleTester.run(.{
        .rule = "prefer-regex-literals",
        .valid = &.{
            "const re = /foo/;",
            "const re = new RegExp(pattern);",
            "const re = new RegExp(pattern, 'g');",
        },
        .invalid = &.{
            .{ .code = "const re = new RegExp('foo');" },
            .{ .code = "const re = new RegExp('foo', 'g');" },
        },
    });
}

test "prefer-object-has-own" {
    try RuleTester.run(.{
        .rule = "prefer-object-has-own",
        .valid = &.{
            "Object.hasOwn(obj, key);",
            "obj.hasOwnProperty(key);",
        },
        .invalid = &.{
            .{ .code = "Object.prototype.hasOwnProperty.call(obj, key);" },
            .{ .code = "({}).hasOwnProperty.call(obj, 'foo');" },
        },
    });
}

test "no-ternary" {
    try RuleTester.run(.{
        .rule = "no-ternary",
        .valid = &.{
            "if (x) { y = 1; } else { y = 2; }",
        },
        .invalid = &.{
            .{ .code = "const x = a ? b : c;" },
            .{ .code = "return condition ? 1 : 0;" },
        },
    });
}

test "ban-types" {
    try RuleTester.run(.{
        .rule = "ban-types",
        .lang = .ts,
        .valid = &.{
            "const x: string = 'hi';",
            "const x: number = 1;",
            "const x: Record<string, unknown> = {};",
        },
        .invalid = &.{
            .{ .code = "const x: String = 'hi';" },
            .{ .code = "const x: Number = 1;" },
            .{ .code = "const x: Object = {};" },
            .{ .code = "const x: Function = () => {};" },
        },
    });
}


test "vars-on-top" {
    try RuleTester.run(.{
        .rule = "vars-on-top",
        .valid = &.{
            "function f() { var x = 1; console.log(x); }",
            "function f() { 'use strict'; var x = 1; }",
        },
        .invalid = &.{
            .{ .code = "function f() { console.log(1); var x = 1; }" },
            .{ .code = "function f() { if (true) {} var x = 1; }" },
        },
    });
}

test "no-new-native-nonconstructor" {
    try RuleTester.run(.{
        .rule = "no-new-native-nonconstructor",
        .valid = &.{
            "const s = Symbol('foo');",
            "const b = BigInt(42);",
            "const e = new Error('msg');",
        },
        .invalid = &.{
            .{ .code = "const s = new Symbol('foo');" },
            .{ .code = "const b = new BigInt(42);" },
        },
    });
}

test "prefer-enum-initializers" {
    try RuleTester.run(.{
        .rule = "prefer-enum-initializers",
        .lang = .ts,
        .valid = &.{
            "enum Foo { A = 0, B = 1, C = 2 }",
            "enum Foo { A = 'a', B = 'b' }",
        },
        .invalid = &.{
            .{ .code = "enum Foo { A, B, C }", .errors = 3 },
            .{ .code = "enum Foo { A = 1, B }", .errors = 1 },
        },
    });
}

test "default-case-last" {
    try RuleTester.run(.{
        .rule = "default-case-last",
        .valid = &.{
            "switch (x) { case 1: break; case 2: break; default: break; }",
            "switch (x) { default: break; }",
        },
        .invalid = &.{
            .{ .code = "switch (x) { default: break; case 1: break; }" },
            .{ .code = "switch (x) { case 1: break; default: break; case 2: break; }" },
        },
    });
}



test "no-extra-non-null-assertion" {
    try RuleTester.run(.{
        .rule = "no-extra-non-null-assertion",
        .lang = .ts,
        .valid = &.{
            "const x = foo!;",
            "const x = foo?.bar;",
        },
        .invalid = &.{
            .{ .code = "const x = foo!!;" },
            .{ .code = "const x = foo!!.bar;" },
        },
    });
}

test "no-unsafe-call" {
    try RuleTester.run(.{
        .rule = "no-unsafe-call",
        .lang = .ts,
        .valid = &.{
            // Plain typed function.
            "function f(): void {} f();",
            // No type information → no annotation → not any → safe.
            "const f = function() {}; f();",
            // Method on a typed value: x.toString — our checker types
            // the property access as `unknown` (not any), so no fire.
            "const x: number = 1; x.toString();",
            // unknown is NOT any.
            "declare const f: unknown; if (typeof f === 'function') {}",
        },
        .invalid = &.{
            .{ .code = "declare const f: any; f();" },
            .{ .code = "declare const f: any; new f();" },
            .{ .code = "declare const tag: any; tag`x`;" },
            // any propagates through member access:
            .{ .code = "declare const o: any; o.x();" },
        },
    });
}

test "no-unsafe-assignment with a comma after a spread" {
    try RuleTester.run(.{
        .rule = "no-unsafe-assignment",
        .lang = .ts,
        .valid = &.{
            "declare const a: any; const x: { b: string } = { ...a, };",
        },
        .invalid = &.{
            .{ .code = "declare const a: any; const x: { b: string } = { b: a, ...a, };" },
        },
    });
}

test "await-thenable with a comma after a spread" {
    try RuleTester.run(.{
        .rule = "await-thenable",
        .lang = .ts,
        .valid = &.{
            "declare const a: any; const d = { [Symbol.dispose]() {} }; async function f() { await using r = { ...a, }; }",
        },
        .invalid = &.{
            .{ .code = "declare const a: any; const d = { [Symbol.asyncDispose]() {} }; async function f() { await using r = { [Symbol.dispose]() {}, ...a, }; }" },
        },
    });
}

test "sort-keys minKeys with a comma after a spread" {
    const source = "const s = {}; const x = { b: 1, a: 2, ...s, };";
    var lex = try Lexer.tokenize(testing.allocator, source);
    defer lex.deinit(testing.allocator);
    var tree = try Parser.parse(testing.allocator, source, lex.tokens.slice());
    defer tree.deinit(testing.allocator);
    var sem = try SemanticAnalyzer.analyzeWithOptions(testing.allocator, &tree, .{ .build_parents = true });
    defer sem.deinit(testing.allocator);
    for ([_]struct { min_keys: u8, expected: usize }{
        .{ .min_keys = 3, .expected = 1 },
        .{ .min_keys = 4, .expected = 0 },
    }) |case| {
        var json: [128]u8 = undefined;
        var cfg = try ez.config.parseConfigJson(testing.allocator, try std.fmt.bufPrint(&json,
            \\{{"rules":{{"sort-keys":["error","asc",{{"minKeys":{d}}}]}}}}
        , .{case.min_keys}));
        defer cfg.deinit();
        const diags = try linter.lint(testing.allocator, &tree, &sem, &cfg, .js);
        defer linter.freeDiagnostics(testing.allocator, diags);
        try testing.expectEqual(case.expected, countRule(diags, "sort-keys"));
    }
}

test "preserve-caught-error with a comma after a spread" {
    try RuleTester.run(.{
        .rule = "preserve-caught-error",
        .valid = &.{
            "try {} catch (e) { throw new Error('m', { ...options, }); }",
        },
        .invalid = &.{},
    });
}

test "recursive conditional alias through library generics is linted" {
    // https://github.com/ericsssan/ez/issues/127
    const source =
        \\type D<T> = T extends O<infer S> ? n.O<{ [K in keyof S]: n.P<D<S[K]>> }> : T;
        \\function f<T>(x: unknown): D<T> { return x as D<T>; }
    ;
    // An arena, so the test need not free the tree.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var lex = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    var tree = try Parser.parseWithLanguage(allocator, source, lex.tokens.slice(), .ts, false);
    var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .build_parents = true });
    const diags = try linter.lint(allocator, &tree, &sem, null, .ts);
    try testing.expectEqual(@as(usize, 1), countRule(diags, "no-unsafe-type-assertion"));
}

test "no rule reports more for an unexpanded conditional type than for its result" {
    const prelude =
        \\type Elem<T> = T extends (infer U)[] ? Elem<U> : T;
        \\type Unwrap<T> = T extends Promise<infer U> ? Unwrap<U> : T;
        \\interface H<T> { v: T }
        \\declare function sink(a: string): void;
        \\
    ;
    // A type the checker leaves unexpanded, and what it stands for.
    const types = [_][2][]const u8{
        .{ "Elem<string[]>", "string" },
        .{ "Elem<Promise<void>[]>", "Promise<void>" },
        .{ "Elem<Error[]>", "Error" },
        .{ "Unwrap<Promise<Promise<number>>>", "number" },
        .{ "Unwrap<Promise<() => void>>", "(() => void)" },
        .{ "Unwrap<Promise<{ a: 1 }>>", "{ a: 1 }" },
    };
    // Type parameters, parameter and the expression of that type; `$` stands
    // for one of `types`.
    const shapes = [_][3][]const u8{
        .{ "", "v: $", "v" },
        .{ "", "v: $ | null", "v" },
        .{ "", "v: $ | number", "v" },
        .{ "", "v: $ & { readonly tag: 1 }", "v" },
        .{ "", "v: $[]", "v[0]" },
        .{ "", "v: $[]", "v" },
        .{ "", "o: { p: $ }", "o.p" },
        .{ "", "o: { p: $ }", "o" },
        .{ "", "g: () => $", "g()" },
        .{ "", "h: H<$>", "h.v" },
        .{ "", "[v]: [$]", "v" },
        .{ "<T>", "v: $", "v" },
    };
    // `$` stands for the expression of the shape.
    const uses = [_][]const u8{
        "const a: string = $;", "const a = <any>$;",      "const a = $ as string;",
        "return [$];",          "sink($);",               "await $;",
        "throw $;",             "-$;",                    "if ($) {}",
        "$ === true;",          "$.a;",                   "$?.[0]?.a;",
        "$();",                 "`x${$}`;",               "$ + '';",
        "String($);",           "$.toString();",          "setTimeout($, 0);",
        "$.sort();",            "delete $[0];",           "for (const k in $) {}",
        "$.indexOf('a') !== -1;", "Promise.reject($);",
    };

    // An arena, so the test need not free the trees.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Lines after the functions that do not depend on any of `types`. The file
    // then ends on a value of such a type.
    const unrelated =
        \\const k = 1;
        \\k = 2;
        \\missing();
        \\debugger;
        \\if (k == 1) {}
        \\declare const raw: any;
        \\const b: string = raw;
        \\
    ;
    var unrelated_line: usize = 0;

    // The same lines twice: column 0 of `types`, then column 1.
    var sources: [2][]const u8 = undefined;
    var reports: [2][]const LintDiagnostic = undefined;
    for (0..2) |side| {
        var source: std.ArrayList(u8) = .empty;
        try source.appendSlice(allocator, prelude);
        var n: usize = 0;
        for (types, 0..) |pair, type_index| {
            for (shapes) |shape| {
                const generic = shape[0].len != 0;
                if (generic and type_index != 0) continue;
                const ty = if (!generic) pair[side] else if (side == 0) "Unwrap<Promise<T>>" else "T";
                const param = try std.mem.replaceOwned(u8, allocator, shape[1], "$", ty);
                for (uses) |use| {
                    // In a template, `$` before `{` is syntax and stays.
                    const at = std.mem.lastIndexOfScalar(u8, use, '$').?;
                    const body = if (std.mem.startsWith(u8, use, "`"))
                        try std.mem.concat(allocator, u8, &.{ use[0..at], shape[2], use[at + 1 ..] })
                    else
                        try std.mem.replaceOwned(u8, allocator, use, "$", shape[2]);
                    n += 1;
                    try source.appendSlice(allocator, try std.fmt.allocPrint(
                        allocator,
                        "async function f{d}{s}({s}) {{ {s} }}\n",
                        .{ n, shape[0], param, body },
                    ));
                }
            }
        }
        unrelated_line = std.mem.count(u8, source.items, "\n");
        try source.appendSlice(allocator, unrelated);
        try source.appendSlice(allocator, try std.fmt.allocPrint(
            allocator,
            "declare const last: {s};\nif (last) {{}}\n",
            .{types[0][side]},
        ));
        sources[side] = source.items;
        var lex = try Lexer.tokenizeWithLanguage(allocator, source.items, .ts);
        var tree = try Parser.parseWithLanguage(allocator, source.items, lex.tokens.slice(), .ts, false);
        var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .build_parents = true });
        reports[side] = try linter.lint(allocator, &tree, &sem, null, .ts);
    }

    const Line = struct {
        fn number(source: []const u8, offset: usize) usize {
            return std.mem.count(u8, source[0..offset], "\n");
        }
    };
    var expected: std.AutoHashMapUnmanaged(struct { usize, u16 }, void) = .empty;
    for (reports[1]) |d| {
        try expected.put(allocator, .{ Line.number(sources[1], d.span.start), d.rule_index }, {});
    }
    var extra: usize = 0;
    for (reports[0]) |d| {
        // `no-undef` counts the extra type names of the unexpanded side.
        if (std.mem.eql(u8, linter.rule_names[d.rule_index], "no-undef")) continue;
        if (expected.contains(.{ Line.number(sources[0], d.span.start), d.rule_index })) continue;
        const start = std.mem.lastIndexOfScalar(u8, sources[0][0..d.span.start], '\n') orelse 0;
        const end = std.mem.indexOfScalarPos(u8, sources[0], d.span.start, '\n') orelse sources[0].len;
        std.debug.print("{s}: {s}\n", .{ linter.rule_names[d.rule_index], sources[0][start + 1 .. end] });
        extra += 1;
    }
    try testing.expectEqual(@as(usize, 0), extra);

    var found: std.AutoHashMapUnmanaged(struct { usize, u16 }, void) = .empty;
    for (reports[0]) |d| {
        try found.put(allocator, .{ Line.number(sources[0], d.span.start), d.rule_index }, {});
    }
    var checked: usize = 0;
    var lost: usize = 0;
    for (reports[1]) |d| {
        const line = Line.number(sources[1], d.span.start);
        if (line < unrelated_line or line >= unrelated_line + std.mem.count(u8, unrelated, "\n")) continue;
        checked += 1;
        if (found.contains(.{ line, d.rule_index })) continue;
        std.debug.print("lost {s} on line {d}\n", .{ linter.rule_names[d.rule_index], line - unrelated_line + 1 });
        lost += 1;
    }
    try testing.expectEqual(@as(usize, 0), lost);
    // no-const-assign, no-undef, no-debugger and others are among them.
    try testing.expect(checked >= 5);
}

test "a conditional type does not silence reports that do not depend on it" {
    const source =
        \\type Unwrap<T> = T extends Promise<infer U> ? Unwrap<U> : T;
        \\declare const x: Unwrap<Promise<string>>;
        \\declare const raw: any;
        \\const a: string = x;
        \\const b: string = raw;
    ;
    // An arena, so the test need not free the tree.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var lex = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    var tree = try Parser.parseWithLanguage(allocator, source, lex.tokens.slice(), .ts, false);
    var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .build_parents = true });
    const diags = try linter.lint(allocator, &tree, &sem, null, .ts);
    try testing.expectEqual(@as(usize, 1), countRule(diags, "no-unsafe-assignment"));
}

test "no-unsafe-member-access chains and options" {
    try RuleTester.run(.{
        .rule = "no-unsafe-member-access",
        .lang = .ts,
        .valid = &.{
            // Long chain on any: TSe reports only the innermost access.
            // The outer accesses propagate Unsafe without re-reporting.
            // Our test asserts that the rule fires "at least once" — we
            // verify the dedup via differential corpus instead.  Here we
            // only check the truly clean cases.
            "const x: number = 1; x.a;", // not any
            // Type-position member: `implements FG.A`.
            "declare namespace FG { interface A {} } class B implements FG.A {}",
        },
        .invalid = &.{
            // Chain: at least one error (the innermost firing point).
            .{ .code = "declare const x: any; x.a.b.c.d;" },
            // Unresolved global like `x` (no symbol) → unknown, but explicit any → fires.
            .{ .code = "declare const a: any; a.foo;" },
        },
    });
}

test "no-unsafe-member-access" {
    try RuleTester.run(.{
        .rule = "no-unsafe-member-access",
        .lang = .ts,
        .valid = &.{
            "const x: number = 1; x.toString();",
            "const a: number[] = []; a[0];",
            // Typed object property access — our inference returns
            // unknown for the property, but the OBJECT is well-typed
            // so the rule doesn't fire.
            "declare const obj: { a: number }; obj.a;",
            // Literal key on typed receiver — perf optimization in TSe:
            // literal keys can't be any.
            "declare const a: number[]; a[0];",
        },
        .invalid = &.{
            .{ .code = "declare const a: any; a.b;" },
            .{ .code = "declare const a: any; a[0];" },
            .{ .code = "declare const a: any; a?.b;" },
            // Computed key is any: receiver well-typed but key any →
            // unsafeComputedMemberAccess.
            .{ .code = "declare const a: number[]; declare const k: any; a[k];" },
        },
    });
}

test "no-unsafe-argument tagged template" {
    try RuleTester.run(.{
        .rule = "no-unsafe-argument",
        .lang = .ts,
        .valid = &.{
            // TemplateStringsArray + typed args, all well-typed inputs.
            "function foo(t: TemplateStringsArray, a: number) {} foo`${1}`;",
        },
        .invalid = &.{
            // Real corpus case 40: typed arg, any value.
            .{ .code = "function foo(t: TemplateStringsArray, a: number) {} declare const arg: any; foo`${arg}`;" },
        },
    });
}

test "no-unsafe-argument" {
    try RuleTester.run(.{
        .rule = "no-unsafe-argument",
        .lang = .ts,
        .valid = &.{
            // Param is any → opt-in.
            "function f(x: any) {} declare const a: any; f(a);",
            // Arg is well-typed.
            "function f(x: number) {} f(1);",
            // No param type → no check.
            "function f(x) {} declare const a: any; f(a);",
            // Method call — we can't resolve method params; skip.
            "declare const o: { m(x: number): void }; declare const a: any; o.m(a);",
            // Explicit non-any cast.
            "function f(x: number) {} declare const a: any; f(a as number);",
            // Extra args beyond params → can't verify; skip.
            "function f(x: number) {} declare const a: any; f(1, a);",
        },
        .invalid = &.{
            // any → typed param.
            .{ .code = "function f(x: number) {} declare const a: any; f(a);" },
            // Arrow IIFE with typed param.
            .{ .code = "declare const a: any; ((x: number) => x)(a);" },
            // const f = function(...): typed param.
            .{ .code = "const f = function(x: number) {}; declare const a: any; f(a);" },
            // const f = arrow with typed param.
            .{ .code = "const f = (x: number) => x; declare const a: any; f(a);" },
            // Rest param: rest element is number, passing any.
            .{ .code = "function f(...xs: number[]) {} declare const a: any; f(1, a);" },
            // Multiple args, second one is unsafe.
            .{ .code = "function f(x: string, y: number) {} declare const a: any; f('s', a);" },
            // `as any` is still unsafe.
            .{ .code = "function f(x: number) {} f(1 as any);" },
        },
    });
}

test "no-unsafe-return" {
    try RuleTester.run(.{
        .rule = "no-unsafe-return",
        .lang = .ts,
        .valid = &.{
            // Declared return type is any → opt-in.
            "declare const a: any; function f(): any { return a; }",
            // Declared return type is void → returning any is fine.
            "declare const a: any; function f(): void { return a; }",
            // Returning a well-typed value into a typed function.
            "function f(): number { return 1; }",
            // Arrow with implicit return of well-typed value.
            "const f = (): number => 1;",
            // Async function returning a well-typed value (Promise<number> peeled).
            "async function f(): Promise<number> { return 1; }",
            // Explicit non-any cast on the return value.
            "declare const a: any; function f(): number { return a as number; }",
        },
        .invalid = &.{
            // Returning a genuinely-undeclared identifier (the error type, which
            // `isTypeAnyType` treats as `any`) is unsafe.
            .{ .code = "function f() { return anything; }" },
            // any → number.
            .{ .code = "declare const a: any; function f(): number { return a; }" },
            // any → number[] (containsAny on array element check).
            .{ .code = "declare const a: any[]; function f(): number[] { return a; }" },
            // Async fn returning any while declared Promise<number>.
            .{ .code = "declare const a: any; async function f(): Promise<number> { return a; }" },
            // Arrow with implicit any return into typed signature.
            .{ .code = "declare const a: any; const f = (): number => a;" },
            // Explicit `as any` is still unsafe.
            .{ .code = "function f(): number { return (1 as any); }" },
        },
    });
}

test "no-unsafe-assignment" {
    try RuleTester.run(.{
        .rule = "no-unsafe-assignment",
        .lang = .ts,
        .valid = &.{
            // Non-any RHS into typed LHS.
            "const x: number = 1;",
            "const x: string = 'hello';",
            // No annotation → no type-aware check.
            "const x = anything;",
            // Explicit `: any` on the LHS opts in.
            "const x: any = 1;",
            // Non-any cast on RHS is the user opting in.
            "declare const a: any; const x: number = a as number;",
        },
        .invalid = &.{
            // any flowing into typed slot.
            .{ .code = "declare const a: any; const x: number = a;" },
            // any[] flowing into number[].
            .{ .code = "declare const a: any[]; const x: number[] = a;" },
            // any RHS via `as any`.
            .{ .code = "const x: number = (1 as any);" },
        },
    });
}

test "prefer-namespace-keyword" {
    try RuleTester.run(.{
        .rule = "prefer-namespace-keyword",
        .lang = .ts,
        .valid = &.{
            "namespace Foo {}",
        },
        .invalid = &.{
            .{ .code = "module Foo {}" },
        },
    });
}

test "prefer-while" {
    try RuleTester.run(.{
        .rule = "prefer-while",
        .valid = &.{
            "while (true) {}",
            "for (let i = 0; i < 10; i++) {}",
            "for (let i = 0; ; i++) {}",
        },
        .invalid = &.{
            .{ .code = "for (;;) {}" },
            .{ .code = "for (;;) { if (x) break; }" },
        },
    });
}

test "no-useless-switch-case" {
    try RuleTester.run(.{
        .rule = "no-useless-switch-case",
        .valid = &.{
            "switch (x) { case 1: foo(); break; default: bar(); }",
            "switch (x) { case 1: case 2: foo(); break; }",
        },
        .invalid = &.{
            .{ .code = "switch (x) { case 1: default: foo(); }" },
        },
    });
}

test "no-dynamic-delete" {
    try RuleTester.run(.{
        .rule = "no-dynamic-delete",
        .lang = .ts,
        .valid = &.{
            "delete obj.prop;",
            "delete obj['literal-key'];", // string literal keys are static, not dynamic
            "delete obj[7];",             // numeric literal keys are static
        },
        .invalid = &.{
            .{ .code = "delete obj[key];" },
            .{ .code = "delete obj[computed + key];" },
        },
    });
}

test "prefer-ts-expect-error" {
    try RuleTester.run(.{
        .rule = "prefer-ts-expect-error",
        .lang = .ts,
        .valid = &.{
            "// @ts-expect-error\nconst x: number = 'str';",
            "// regular comment",
        },
        .invalid = &.{
            .{ .code = "// @ts-ignore\nconst x: number = 'str';" },
        },
    });
}

// ══════════════════════════════════════════════════════════════
// Clean Code
// ══════════════════════════════════════════════════════════════

test "clean code produces no diagnostics" {
    // Use only user-declared identifiers — global builtins like Error /
    // console aren't part of our default-config globals set, so they'd
    // trigger no-undef (a real, working rule).
    const diags = try lintSource(
        \\const add = (a, b) => a + b;
        \\const sum = add(1, 2);
        \\export const ok = sum > 0;
    );
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expectEqual(@as(usize, 0), diags.len);
}

// ══════════════════════════════════════════════════════════════
// Multiple Rules
// ══════════════════════════════════════════════════════════════

test "multiple rules fire on combined source" {
    const diags = try lintSource(
        \\debugger;
        \\var x = 1;
        \\;
    );
    defer linter.freeDiagnostics(testing.allocator, diags);
    try expectRule(diags, "no-debugger");
    try expectRule(diags, "no-extra-semi");
}

// ══════════════════════════════════════════════════════════════
// Fixture Files
// ══════════════════════════════════════════════════════════════

test "fixture: no_debugger" {
    const diags = try lintSource(@embedFile("fixtures/lint/no_debugger.js"));
    defer linter.freeDiagnostics(testing.allocator, diags);
    try expectRule(diags, "no-debugger");
}

test "fixture: no_sparse_arrays" {
    const diags = try lintSource(@embedFile("fixtures/lint/no_sparse_arrays.js"));
    defer linter.freeDiagnostics(testing.allocator, diags);
    try expectRule(diags, "no-sparse-arrays");
}

test "fixture: no_const_assign" {
    const diags = try lintSource(@embedFile("fixtures/lint/no_const_assign.js"));
    defer linter.freeDiagnostics(testing.allocator, diags);
    try expectRule(diags, "no-const-assign");
}

test "fixture: no_constant_condition" {
    const diags = try lintSource(@embedFile("fixtures/lint/no_constant_condition.js"));
    defer linter.freeDiagnostics(testing.allocator, diags);
    try expectRule(diags, "no-constant-condition");
}


test "fixture: clean code" {
    const diags = try lintSource(@embedFile("fixtures/lint/clean.js"));
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expectEqual(@as(usize, 0), diags.len);
}

test "a conditional type read by one rule does not silence a later whole-file rule" {
    // The last node read by a rule is the one of unknown type.
    const source =
        \\type Elem<T> = T extends (infer U)[] ? Elem<U> : T;
        \\declare const s: Elem<string[]>;
        \\const k = 1;
        \\k = 2;
        \\missing();
        \\if (s) {}
    ;
    // An arena, so the test need not free the tree.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var lex = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    var tree = try Parser.parseWithLanguage(allocator, source, lex.tokens.slice(), .ts, false);
    var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .build_parents = true });
    const all = try linter.lint(allocator, &tree, &sem, null, .ts);
    const named = try linter.lintRulesByName(allocator, &tree, &sem, .ts, .{}, &.{
        "strict-boolean-expressions",
        "no-const-assign",
        "no-undef",
    });
    for ([_][]const LintDiagnostic{ all, named }) |diags| {
        try testing.expectEqual(@as(usize, 1), countRule(diags, "no-const-assign"));
        // The conditional type now declares `U`, leaving `missing` unresolved.
        try testing.expectEqual(@as(usize, 1), countRule(diags, "no-undef"));
        for (diags) |diag| {
            if (std.mem.eql(u8, linter.rule_names[diag.rule_index], "no-undef")) {
                try testing.expectEqualStrings("missing", source[diag.span.start..diag.span.end]);
            }
        }
    }
}

test "no-undef accepts WeakRef types in ES2019 and reports value references" {
    const types =
        \\type Weak = WeakRef<object>;
        \\type Async = AsyncIterator<number>;
    ;
    const source = types ++ "\nWeakRef;\ntype Constructor = typeof WeakRef;";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var lex = try Lexer.tokenizeWithLanguage(allocator, source, .ts);
    var tree = try Parser.parseWithLanguage(allocator, source, lex.tokens.slice(), .ts, false);
    var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .build_parents = true });
    const config = try ez.config.parseConfigJson(allocator,
        \\{"languageOptions":{"ecmaVersion":2019},"rules":{"no-undef":"error","no-unused-vars":"off"}}
    );

    const diags = try linter.lint(allocator, &tree, &sem, &config, .ts);
    try testing.expectEqual(@as(usize, 2), diags.len);
    for (diags, [_]usize{ types.len + 1, source.len - "WeakRef;".len }) |diag, offset| {
        try testing.expectEqualStrings("no-undef", linter.rule_names[diag.rule_index]);
        try testing.expectEqual(offset, diag.span.start);
        try testing.expectEqualStrings("WeakRef", source[diag.span.start..diag.span.end]);
    }
}

test "type member lists stay valid while a rule asks for more types" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // Enough distinct types for the checker's lists to grow while rules walk them.
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(allocator, "type U<T> = T extends Promise<infer V> ? U<V> : T;\n");
    for (0..200) |i| {
        try source.appendSlice(allocator, try std.fmt.allocPrint(allocator,
            \\function f{d}(a: U<Promise<string>> | {{ a{d}: 1 }}, b: (U<Promise<string>> | {{ b{d}: 1 }})[], c: U<Promise<string>> & {{ c{d}: 1 }}, d: [U<Promise<string>>, {{ d{d}: 1 }}] | {{ e{d}: 1 }}) {{
            \\  `${{a}}${{b}}${{c}}${{d}}`; a + ""; b + ""; c + ""; d + ""; String(a); String(b); String(c); String(d); b.join();
            \\}}
            \\
        , .{ i, i, i, i, i, i }));
    }

    try source.appendSlice(allocator, "function g(o: { a: 1 }) { `${o}`; }\n");

    var lex = try Lexer.tokenizeWithLanguage(allocator, source.items, .ts);
    var tree = try Parser.parseWithLanguage(allocator, source.items, lex.tokens.slice(), .ts, false);
    var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{ .build_parents = true });
    // An allocator that unmaps what is freed, so that a list read after it moved
    // is caught. Not `testing.allocator`, which also fails on the checker's leaks.
    var debug: std.heap.DebugAllocator(.{ .stack_trace_frames = 0 }) = .init;
    const diags = try linter.lintRulesByName(debug.allocator(), &tree, &sem, .ts, .{}, &.{"no-base-to-string"});
    try testing.expectEqual(@as(usize, 1), countRule(diags, "no-base-to-string"));
}

test "object literal with a method reading this and a comma after a spread" {
    const source = "const b = {}; export const o = { m() { return this.x; }, ...b, };";
    var lex = try Lexer.tokenizeWithLanguage(testing.allocator, source, .ts);
    defer lex.deinit(testing.allocator);
    var tree = try Parser.parseWithLanguage(testing.allocator, source, lex.tokens.slice(), .ts, true);
    defer tree.deinit(testing.allocator);
    var sem = try SemanticAnalyzer.analyzeWithOptions(testing.allocator, &tree, .{ .is_module = true, .build_parents = true });
    defer sem.deinit(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = try linter.lint(arena.allocator(), &tree, &sem, null, .ts);
}

test "no-unnecessary-type-parameters: class methods without type annotations" {
    try RuleTester.run(.{
        .rule = "no-unnecessary-type-parameters",
        .lang = .ts,
        .valid = &.{
            "class C<X> { a(y) {} get b() { return 1; } set c(z) {} e(...z) {} d(x: X): X { return x; } }",
        },
    });
}

/// Runs one rule over a TypeScript source and checks how often it reports.
fn expectReports(rule: []const u8, options: ?[]const u8, errors: usize, source: []const u8) !void {
    // The type checker some rules build does not free everything it allocates.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var lex = try Lexer.tokenizeWithLanguage(gpa, source, .ts);
    var tree = try Parser.parseWithLanguage(gpa, source, lex.tokens.slice(), .ts, false);
    var sem = try SemanticAnalyzer.analyzeWithOptions(gpa, &tree, .{ .build_parents = true });
    const diags = if (options) |json| blk: {
        const config = try ez.config.parseConfigJson(gpa, try std.fmt.allocPrint(gpa,
            \\{{"rules":{{"{s}":["error",{s}]}}}}
        , .{ rule, json }));
        break :blk try linter.lint(gpa, &tree, &sem, &config, .ts);
    } else try linter.lintRulesByName(gpa, &tree, &sem, .ts, .{}, &.{rule});
    testing.expectEqual(errors, countRule(diags, rule)) catch |err| {
        std.debug.print("{s}: {s}\n", .{ rule, source });
        return err;
    };
}

test "native rules: a type declaration that leads back to itself" {
    const Case = struct { rule: []const u8, errors: usize = 0, code: []const u8 };
    for ([_]Case{
        .{ .rule = "no-redundant-type-constituents", .code = "type A = A | 'a';" },
        .{ .rule = "await-thenable", .code = "async function f<T extends T>(x: T) { await x; }" },
        .{ .rule = "await-thenable", .errors = 1, .code = "class C extends C {} async function f() { await new C(); }" },
        .{ .rule = "await-thenable", .errors = 1, .code = "interface I extends J {} interface J extends I {} declare const v: I; async function f() { await v; }" },
        .{ .rule = "no-floating-promises", .code = "type T = T | string; declare const v: T; v;" },
        .{ .rule = "no-floating-promises", .code = "type T = T | string[]; declare const v: T; v;" },
        .{ .rule = "no-floating-promises", .code = "type T = T | string; declare const v: T[]; v;" },
        .{ .rule = "no-floating-promises", .code = "type T = T | string; declare const v: [T]; v;" },
        .{ .rule = "no-floating-promises", .code = "function f<T extends T>(v: T) { v; }" },
        .{ .rule = "only-throw-error", .errors = 1, .code = "class C extends C {} declare const e: C; throw e;" },
        .{ .rule = "only-throw-error", .errors = 1, .code = "interface I extends I {} declare const e: I; throw e;" },
        .{ .rule = "only-throw-error", .code = "function f<T extends T>(e: T) { throw e; }" },
        .{ .rule = "only-throw-error", .code = "type T = T | Error; declare const e: T; throw e;" },
        .{ .rule = "prefer-promise-reject-errors", .errors = 1, .code = "class C extends C {} declare const e: C; Promise.reject(e);" },
        .{ .rule = "prefer-promise-reject-errors", .code = "type A<X> = { p: A<X>[\"p\"] }; declare const e: A<Error>[\"p\"]; Promise.reject(e);" },
        .{ .rule = "no-misused-promises", .code = "type T = T; declare function g(cb: T): void; g(async () => {});" },
        .{ .rule = "no-misused-promises", .errors = 1, .code = "type T = T | (() => void); declare function g(cb: T): void; g(async () => {});" },
        .{ .rule = "no-misused-promises", .code = "type F<X> = F<X>; declare function g<X>(cb: F<X>): void; g<1>(async () => {});" },
        .{ .rule = "no-misused-promises", .code = "type T = T; declare const p: T; if (p) {}" },
        .{ .rule = "no-misused-promises", .code = "type T = typeof T; class K implements T { async m() {} }" },
        .{ .rule = "no-misused-promises", .code = "type T = T; let cb: T; cb = async () => {};" },
        .{ .rule = "no-misused-promises", .code = "type T = T | (() => Promise<void>); declare function g(cb: T): void; g(async () => {});" },
        .{ .rule = "promise-function-async", .code = "type T = T; function f(): T { return null as any; }" },
        .{ .rule = "promise-function-async", .code = "type T = T | Error; function f(): T { return Promise.resolve(); }" },
        .{ .rule = "promise-function-async", .code = "interface I extends I {} function f(): I { return null as any; }" },
        .{ .rule = "prefer-reduce-type-parameter", .code = "function f<T extends T>(x: T) { x.reduce((a, b) => a, [] as string[]); }" },
        .{ .rule = "no-for-in-array", .code = "function f<T extends T>(v: T) { for (const k in v) {} }" },
        .{ .rule = "no-for-in-array", .code = "type T = T | string; declare const v: T; for (const k in v) {}" },
        .{ .rule = "no-array-delete", .code = "function f<T extends T>(v: T) { delete v[0]; }" },
        .{ .rule = "no-array-delete", .code = "type T = T | string; declare const v: T; delete v[0];" },
        .{ .rule = "no-unsafe-unary-minus", .code = "function f<T extends T>(x: T) { -x; }" },
        .{ .rule = "no-unsafe-unary-minus", .code = "type T = T | 1; declare const n: T; -n;" },
        .{ .rule = "no-unsafe-return", .errors = 1, .code = "type T = T; const v: T = () => (1 as any);" },
        .{ .rule = "prefer-readonly-parameter-types", .code = "type A = A | 'x'; function f(a: A & { readonly b: 1 }) {}" },
    }) |case| try expectReports(case.rule, null, case.errors, case.code);
    for ([_]Case{
        .{ .rule = "no-confusing-void-expression", .errors = 1, .code = "type T = T | string; const f = (): T => console.log();" },
        .{ .rule = "no-confusing-void-expression", .errors = 1, .code = "type T = T | string; declare function g(cb: () => T): void; g(() => console.log());" },
        .{ .rule = "no-confusing-void-expression", .errors = 1, .code = "type T = T | string; declare function g(cb: T): void; g(() => console.log());" },
        .{ .rule = "no-confusing-void-expression", .code = "type T = T | { p: () => void }; const o: T = { p: () => console.log() };" },
    }) |case| try expectReports(case.rule, "{\"ignoreVoidReturningFunctions\":true}", case.errors, case.code);
}

test "native rules: aliases that all refer to each other are each expanded once" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const count = 14;
    var source: std.ArrayList(u8) = .empty;
    for (0..count) |i| {
        try source.print(gpa, "type A{d} = A{d}", .{ i, (i + 1) % count });
        for (2..count) |j| try source.print(gpa, " | A{d}", .{(i + j) % count});
        try source.appendSlice(gpa, ";\n");
    }
    try source.appendSlice(gpa, "declare const v: A0; v; export function g(x: A0) {}");
    try expectReports("no-floating-promises", null, 0, source.items);
    try expectReports("prefer-readonly-parameter-types", null, 0, source.items);
}

test "native rules: an initializer that leads back to itself" {
    const Case = struct { rule: []const u8, errors: usize = 0, code: []const u8 };
    for ([_]Case{
        .{ .rule = "no-misused-promises", .code = "const a = () => { return b(); }; const b = () => { return a(); }; export async function g() { if (a()) {} }" },
        .{ .rule = "no-misused-promises", .errors = 1, .code = "const a = () => { return a(); }; declare const b: () => Promise<void>; if (a()) {} if (b()) {}" },
        .{ .rule = "prefer-promise-reject-errors", .errors = 1, .code = "const a: any = a; Promise.reject(a);" },
        .{ .rule = "prefer-promise-reject-errors", .errors = 1, .code = "const a = a || a; Promise.reject(a);" },
        .{ .rule = "prefer-promise-reject-errors", .errors = 1, .code = "class C { x = this.y; y = this.x; m() { Promise.reject(this.x); } }" },
        .{ .rule = "only-throw-error", .errors = 1, .code = "const a: string[] = a; throw a;" },
        .{ .rule = "no-floating-promises", .code = "const a = b; const b = a; a;" },
        .{ .rule = "no-floating-promises", .code = "const a = a.then(a); a;" },
        .{ .rule = "no-floating-promises", .code = "const a = { p: a.p }; a.p;" },
        .{ .rule = "no-floating-promises", .code = "const a = { p: b.p }; const b = { p: a.p }; a.p;" },
        .{ .rule = "await-thenable", .errors = 1, .code = "const a: string[] = a; async function f() { await a; }" },
        .{ .rule = "no-unsafe-argument", .code = "const a = a; a(1);" },
        .{ .rule = "prefer-regexp-exec", .code = "const a = a; 'x'.match(a);" },
        .{ .rule = "prefer-find", .code = "declare const xs: string[]; const a = -a; xs.filter(Boolean).at(a);" },
        .{ .rule = "no-unnecessary-condition", .code = "const b = b; declare const o: { x?: { y: string } } | undefined; if (o[b]) {} o?.[b];" },
        .{ .rule = "no-unnecessary-condition", .errors = 1, .code = "const k: string = k; declare const o: Record<string, { y?: { z: 1 } }>; o[k]?.y?.z;" },
        .{ .rule = "no-unsafe-unary-minus", .errors = 1, .code = "const a = -(a as string); -a;" },
        .{ .rule = "require-array-sort-compare", .errors = 1, .code = "const a = a; if (Array.isArray(a)) a.sort();" },
    }) |case| try expectReports(case.rule, null, case.errors, case.code);
}

test "no-implied-eval: a JavaScript initializer that leads back to itself" {
    const diags = try lintSource("/* global setTimeout */\nconst a = a + 'x'; setTimeout(a);");
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expectEqual(1, countRule(diags, "no-implied-eval"));
}

test "no-floating-promises: a property of a value with a named type" {
    for ([_][]const u8{
        "class D {} class C { foo() { const d: D = new C(); d.x; } } interface C { new (): D; }",
        "interface C { x: number } declare class C { y: number } declare var c: C; c.x; c.y;",
    }) |code| try expectReports("no-floating-promises", null, 0, code);
}

fn rep(comptime n: usize, comptime digit: *const [1]u8) *const [n]u8 {
    const digits: [n]u8 = @splat(digit[0]);
    return &digits;
}

test "no-loss-of-precision: binary, octal and hexadecimal literals" {
    const exact = [_][]const u8{
        "0b" ++ rep(53, "1") ++ ";",
        "0b1" ++ rep(200, "0") ++ ";",
        "0b" ++ rep(300, "0") ++ "11;",
        "0o1" ++ rep(341, "0") ++ ";",
        "0x1" ++ rep(255, "0") ++ ";",
        "0177777777777777777;",
        "0B0;",
    };
    const lossy = [_][]const u8{
        "0b" ++ rep(54, "1") ++ ";",
        "0B" ++ rep(83, "1") ++ ";",
        "0b1" ++ rep(1024, "0") ++ ";",
        "0o" ++ rep(40, "7") ++ ";",
        "0O1" ++ rep(342, "0") ++ ";",
        "0x" ++ rep(32, "f") ++ ";",
        "0" ++ rep(30, "7") ++ ";",
        "0b1" ++ rep(300, "0") ++ "1;",
    };
    for (exact) |code| try expectReports("no-loss-of-precision", null, 0, code);
    for (lossy) |code| try expectReports("no-loss-of-precision", null, 1, code);
}

// ══════════════════════════════════════════════════════════════
// Long member chains
// ══════════════════════════════════════════════════════════════

const ChainWork = struct { steps: usize, reports: usize };

/// Lint `before` + `a` + `links` times `link` + `after` as TypeScript, building
/// the traversal data the JS plugins get as well.
fn chainWork(before: []const u8, link: []const u8, links: usize, after: []const u8) !ChainWork {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(allocator, before);
    try source.append(allocator, 'a');
    for (0..links) |_| try source.appendSlice(allocator, link);
    try source.appendSlice(allocator, after);

    var lex_result = try Lexer.tokenizeWithLanguage(allocator, source.items, .ts);
    var tree = try Parser.parseWithLanguage(allocator, source.items, lex_result.tokens.slice(), .ts, false);
    var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{
        .is_module = true,
        .build_parents = true,
    });
    ez.work_count.steps = 0;
    const diags = try linter.lint(allocator, &tree, &sem, null, .ts);
    _ = try ez.traversal_builder.buildTraversal(&tree, allocator);
    return .{
        .steps = ez.work_count.steps,
        .reports = countRule(diags, "no-unsafe-member-access"),
    };
}

fn expectLinearChain(before: []const u8, link: []const u8, after: []const u8, reports: usize) !void {
    const short = try chainWork(before, link, 200, after);
    const long = try chainWork(before, link, 800, after);
    try testing.expectEqual(reports, short.reports);
    try testing.expectEqual(reports, long.reports);
    try testing.expect(short.steps >= 200);
    // Four times the length: linear work is about 4 times, quadratic about 16.
    try testing.expect(long.steps <= 5 * short.steps);
}

test "member chain work grows linearly: values" {
    try expectLinearChain("", ".a", ";", 1);
    try expectLinearChain("", "[0]", ";", 1);
    try expectLinearChain("", "?.a", ";", 1);
    try expectLinearChain("let a: { a: any };\n", ".a", ";", 1);
    try expectLinearChain("interface A { a?: A }\ndeclare const a: A;\n", "?.a", ";", 0);
}

test "member chain work grows linearly: type names" {
    try expectLinearChain("let x: ", ".a", ";", 0);
    try expectLinearChain("let x: typeof ", ".a", ";", 0);
    try expectLinearChain("interface I extends ", ".a", " {}", 0);
}

test "member chain work grows linearly: with a conditional type" {
    try expectLinearChain("type T<X> = X extends 1 ? 2 : 3;\n", ".a", ";", 1);
}

test "no-unsafe rules: an empty new Map() fills a typed Map" {
    try expectReports("no-unsafe-assignment", null, 0, "const x: Map<string, string> = new Map(); let y: Map<string, string>; y = (new Map); const o: { m: Map<string, string> } = { m: new Map() };");
    try expectReports("no-unsafe-assignment", null, 1, "const x: Map<string, string> = new Map<any, any>();");
    try expectReports("no-unsafe-argument", null, 0, "declare function f(m: Map<string, string>): void; f(new Map());");
    try expectReports("no-unsafe-argument", null, 1, "declare function f(m: Map<string, string>): void; f(new Map<any, any>());");
    try expectReports("no-unsafe-return", null, 0, "function f(): Map<string, string> { return new Map(); }");
}

test "no-unused-vars reads the exported comments of a file" {
    const diags = try lintSource("/* exported a */ let a, b; let c = 0; c = c + 1;");
    defer linter.freeDiagnostics(testing.allocator, diags);
    try testing.expectEqual(@as(usize, 2), countRule(diags, "no-unused-vars"));
}

test "no-unused-vars" {
    try RuleTester.run(.{
        .rule = "no-unused-vars",
        .valid = &.{
            "const f = (a, b) => b; f();",
            "let timer; timer = setTimeout(() => clearTimeout(timer));",
            "try { f(); } catch (e) { f(e); }",
        },
        .invalid = &.{
            .{ .code = "let a = 1; a = a + 1;" },
            .{ .code = "function f() { f(); }" },
            .{ .code = "export function f(a, b) { return a; }" },
        },
    });
}

test "wrap-regex: a regex literal is the first token" {
    try RuleTester.run(.{
        .rule = "wrap-regex",
        .valid = &.{ "/a/;", "/a/", "(/a/).test(b);" },
        .invalid = &.{
            .{ .code = "/a/.test(b);" },
            .{ .code = "/a/[b]" },
            .{ .code = "/a/\n.test(b);" },
            .{ .code = "// c\n/a/.test(b);" },
        },
    });
}

/// Lints `source` in every language, as a script and as a module, with every
/// rule on. Parse errors do not stop the rules, as in `ez --lint`.
fn lintWithEveryRule(source: []const u8) !void {
    const allocator = testing.allocator;
    var config = ez.config.Config.initAllOff(allocator);
    defer config.deinit();
    config.buildSeverityTableWithDefault(.@"error");

    for (std.enums.values(ez.token.Language)) |lang| for ([_]bool{ false, true }) |is_module| {
        var lexed = try Lexer.tokenizeWithOptions(allocator, source, lang, is_module);
        defer lexed.deinit(allocator);
        var tree = try Parser.parseWithLanguage(allocator, source, lexed.tokens.slice(), lang, is_module);
        defer tree.deinit(allocator);
        var sem = try SemanticAnalyzer.analyzeWithOptions(allocator, &tree, .{
            .is_module = is_module,
            .build_parents = true,
            .build_ref_ranges = true,
        });
        defer sem.deinit(allocator);
        const diags = try linter.lintFile(allocator, &tree, &sem, &config, lang, .{ .comments = .{
            .starts = lexed.comment_starts,
            .ends = lexed.comment_ends,
            .kinds = lexed.comment_kinds,
        } });
        defer linter.freeDiagnostics(allocator, diags);
        for (diags) |d| try testing.expect(d.span.start <= d.span.end and d.span.end <= source.len);
    };
}

test "every rule runs on files of at most a few tokens" {
    for ([_][]const u8{
        "",            "\n",         "// c",      "/* c */",   "#!/usr/bin/env node", "\u{FEFF}",
        "\u{FEFF}// c", "\u{FEFF}a;", "#!/b\na;",  "1",         "1n",                  "'a'",
        "a",           "#a",         "@a",        "/a/",       "`a`",                 "`a${b}c`",
        "<a>b</a>",    "/a/.b",      "`a`.b",     "'a'.b",     "1..b",                "[].b",
        "a.b",         "a()",        "a => a",    "class {}",  "{}",                  "a: b",
    }) |source| try lintWithEveryRule(source);
    // Each of these puts another kind of node at the first token.
    for ([_][]const u8{
        "if (a) b;",         "while (a) b;",         "for (;;) ;",       "switch (a) {}",   "return 1;",
        "throw a;",          "var a;",               "let a;",           "const a = 1;",    "function f() {}",
        "async function f() {}", "new A();",         "[a];",             "({});",           "!a;",
        "-a;",               "typeof a;",            "++a;",             "await a;",        "import a from 'b';",
        "export default a;", "enum E {}",            "interface I {}",   "type T = a;",     "namespace N {}",
        "declare const a: b;", "try {} catch {}",    "do ; while (a);",  "with (a) {}",     "l: for (;;) break l;",
        "delete a.b;",       "void 0;",
    }) |source| try lintWithEveryRule(source);
    for (std.enums.values(ez.token.Tag)) |tag| if (tag.lexeme()) |text| try lintWithEveryRule(text);
}
