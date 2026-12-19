"use strict";
const { spawnSync } = require("node:child_process");
const { mkdtempSync, readFileSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join, resolve } = require("node:path");
const { test, expect } = require("bun:test");
const { fixSource, lintSource } = require("../../js/api");
const { lintSourceNative, buildNativeConfig } = require("../../js/index");
const templates = require("../../scripts/eslint-message-templates.json");
const { renderNativeMessage } = require("../../js/native-message");

const builtinMessageRules = {
  "no-buffer-constructor": "error",
  "no-new-native-nonconstructor": "error",
  "no-obj-calls": "error",
};
const builtinMessageSource = [
  "Buffer(8);",
  "Buffer?.(8);",
  "new Buffer(8);",
  "new Symbol('id');",
  "new BigInt(42);",
  "Math();",
  "(globalThis.JSON)?.();",
  "function valid(Symbol, Math) { new Symbol(); Math(); }",
  "Buffer.alloc(8);",
].join("\n");
const bufferReplacement = "is deprecated. Use Buffer.from(), Buffer.alloc(), or Buffer.allocUnsafe() instead.";
const builtinMessages = [
  ["no-buffer-constructor", "deprecated", `Buffer() ${bufferReplacement}`],
  ["no-buffer-constructor", "deprecated", `Buffer() ${bufferReplacement}`],
  ["no-buffer-constructor", "deprecated", `new Buffer() ${bufferReplacement}`],
  ["no-new-native-nonconstructor", "noNewNonconstructor", "`Symbol` cannot be called as a constructor."],
  ["no-new-native-nonconstructor", "noNewNonconstructor", "`BigInt` cannot be called as a constructor."],
  ["no-obj-calls", "unexpectedCall", "'Math' is not a function."],
  ["no-obj-calls", "unexpectedCall", "'JSON' is not a function."],
];

test("lintSource renders native builtin diagnostic messages", async () => {
  const diagnostics = await lintSource(builtinMessageSource, {
    filename: "input.js", rules: builtinMessageRules, noConfigLookup: true,
  });
  expect(diagnostics.map(d => [d.ruleId, d.messageId, d.message])).toEqual(builtinMessages);
  expect(diagnostics.every(d => d.fix === undefined && d.suggestions === undefined)).toBe(true);
});

test("Node CLI JSON renders native builtin diagnostic messages", () => {
  const cwd = mkdtempSync(join(tmpdir(), "ez-native-messages-"));
  try {
    const input = join(cwd, "input.js");
    writeFileSync(input, builtinMessageSource);
    writeFileSync(join(cwd, "eslint.config.cjs"), `module.exports = { rules: ${JSON.stringify(builtinMessageRules)} };`);
    const cli = resolve(__dirname, "../../js/bin/ez.js");
    const result = spawnSync("node", [cli, "lint", "--json", "--fix", "input.js"], { cwd, encoding: "utf8" });
    if (result.error) throw result.error;
    expect(result.status).toBe(1);
    const [{ diagnostics }] = JSON.parse(result.stdout);
    expect(diagnostics.map(d => [d.ruleId, d.messageId, d.message])).toEqual(builtinMessages);
    expect(readFileSync(input, "utf8")).toBe(builtinMessageSource);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
});

for (const [source, literal, message] of [
  [String.raw`/* 😀 */ import fs from '\x66s';`, String.raw`'\x66s'`, "Prefer `node:fs` over `fs`."],
  ['type Path = typeof import("path");', '"path"', "Prefer `node:path` over `path`."],
]) {
  test(`public native Node protocol message and fix for ${source}`, async () => {
    const rule = "prefer-node-protocol";
    const config = {
      filename: "input.ts",
      noConfigLookup: true,
      corePlugins: [{ meta: { name: rule } }],
      rules: { [rule]: "error" },
    };
    const start = source.indexOf(literal);
    const insertion = start + 1;
    const fixed = source.slice(0, insertion) + "node:" + source.slice(insertion);

    expect(await lintSource(source, config)).toEqual([{
      ruleId: rule, messageId: rule, message, severity: 2,
      line: 1, column: start + 1, endLine: 1, endColumn: start + literal.length + 1,
      fix: { range: [insertion, insertion], text: "node:" },
    }]);
    expect(await fixSource(source, config)).toEqual({ fixed, remaining: [] });
    expect(await lintSource(fixed, config)).toEqual([]);
    expect(await lintSource(source, { ...config, rules: { [rule]: "off" } })).toEqual([]);
  });
}

test("public no-array-for-each opt-in renders the Unicorn diagnostic message", async () => {
  const rule = "no-array-for-each";
  const source = "/* 😀 */ items.forEach(visit);\nitems?.forEach(visit);\nReact.Children.forEach(items, visit);";
  const config = { filename: "input.js", noConfigLookup: true, rules: { [rule]: "warn" } };
  const optIn = { ...config, corePlugins: [{ meta: { name: rule } }] };
  const expected = [16, 8].map((column, index) => ({
    ruleId: rule, messageId: "error", message: "Use `for…of` instead of `.forEach(…)`.", severity: 1,
    line: index + 1, column, endLine: index + 1, endColumn: column + "forEach".length,
    fix: undefined,
  }));

  expect(await lintSource(source, config)).toEqual([]);
  expect(await lintSource(source, { ...optIn, rules: { [rule]: "off" } })).toEqual([]);
  expect(await lintSource(source, optIn)).toEqual(expected);
  expect(await fixSource(source, optIn)).toEqual({ fixed: source, remaining: expected });
});

const cases = [
  ["eqeqeq", "if (a == b) {}", "Expected '===' and instead saw '=='."],
  ["eqeqeq", "if (typeof a != 'string') {}", "Expected '!==' and instead saw '!='."],
  ["eqeqeq", "if (a === null) {}", "Expected '==' and instead saw '==='.", ["always", { null: "never" }]],
  ["sort-keys", "const x = {b: 1, a: 2};", "Expected object keys to be in ascending order. 'a' should be before 'b'."],
  ["sort-keys", "const x = {a: 1, b: 2};", "Expected object keys to be in natural insensitive descending order. 'b' should be before 'a'.", ["desc", { natural: true, caseSensitive: false }]],
  ["init-declarations", "let value;", "Variable 'value' should be initialized on declaration."],
  ["init-declarations", "let value = 1;", "Variable 'value' should not be initialized on declaration.", ["never"]],
  ["no-param-reassign", "function f(value) { value = 1; }", "Assignment to function parameter 'value'."],
  ["no-shadow", "const value = 1;\nfunction f() { const value = 2; return value; }", "'value' is already declared in the upper scope on line 1 column 7."],
  ["no-eq-null", "if (value == null) {}", "Use '===' to compare with null."],
  ["no-undef-init", "let value = undefined;", "It's not necessary to initialize 'value' to undefined."],
  ["no-undef-init", "var value = undefined;", "It's not necessary to initialize 'value' to undefined."],
  ["no-empty-function", "function f() {}", "Unexpected empty function 'f'."],
  ["no-empty-function", "const f = () => {};", "Unexpected empty arrow function."],
  ["require-await", "async function f() { return 1; }", "Async function 'f' has no 'await' expression."],
  ["max-params", "function f(a,b,c,d) { return a; }", "Function 'f' has too many parameters (4). Maximum allowed is 3."],
  ["func-names", "const f = function () { return 1; };", "Unexpected unnamed function."],
  ["no-implicit-coercion", "const n = +value;", "Unexpected implicit coercion encountered. Use `Number(value)` instead."],
  ["no-implicit-coercion", "const n = !!value;", "Unexpected implicit coercion encountered. Use `Boolean(value)` instead."],
  ["no-implicit-coercion", "const n = '' + value;", "Unexpected implicit coercion encountered. Use `String(value)` instead."],
];

for (const [rule, source, expected, options = []] of cases) {
  test(`${rule} renders diagnostic data: ${source}`, () => {
    const diagnostics = lintSourceNative(source, { lang: rule === "max-params" ? "ts" : "js", config: buildNativeConfig({ rules: { [rule]: ["error", ...options] } }) });
    expect(diagnostics).toHaveLength(1);
    const d = diagnostics[0];
    const message = renderNativeMessage(templates[rule][d.messageId], d.data);
    expect(message).not.toContain("{{");
    expect(message).toBe(expected);
  });
}

const { escapeHumanOutput } = require("../../js/native-message");
test("public hydration renders native null comparisons and builtin property names", async () => {
  const { lintSource } = require("../../js/api");
  const rules = { "no-eq-null": "error", "no-prototype-builtins": "error" };
  const diagnostics = await lintSource("if (value == null || null != other) obj['hasOwnProperty']('key');", {
    rules, noConfigLookup: true,
  });
  expect(diagnostics.map(d => d.message)).toEqual([
    "Use '===' to compare with null.",
    "Use '!==' to compare with null.",
    "Do not access Object.prototype method 'hasOwnProperty' from target object.",
  ]);
});

test("public hydration retains fixes and multiline operands", async () => {
  const { lintSource } = require("../../js/api");
  const [operator] = await lintSource('if (typeof value == "string") {}', { rules: { eqeqeq: "error" } });
  expect(operator.message).toBe("Expected '===' and instead saw '=='.");
  expect(operator.fix.text).toBe("===");
  const source = "const n = +(\n value\n);";
  const [native] = lintSourceNative(source, { config: buildNativeConfig({ rules: { "no-implicit-coercion": "error" } }) });
  const [hydrated] = await lintSource(source, { rules: { "no-implicit-coercion": "error" } });
  expect(hydrated.message).toBe(renderNativeMessage(templates["no-implicit-coercion"][native.messageId], native.data));
  expect(hydrated.message).toContain("\n");
  expect(escapeHumanOutput(hydrated.message)).not.toContain("\n");
});
test("human messages escape multiline operands and runner commands", () => {
  const raw = "Number(a\n::warning::oops\r\u001b[31m##[error])";
  const escaped = escapeHumanOutput(raw);
  expect(escaped).not.toMatch(/[\r\n\u001b]/);
  expect(escaped).not.toContain("::warning::");
  expect(escaped).not.toContain("##[error]");
  expect(JSON.parse(JSON.stringify({ message: raw })).message).toBe(raw);
});
for (const [prefix, line, column] of [["const emoji = \"😀\"; ", 1, 27], ["// x\r", 2, 7], ["// x\r\n", 2, 7]]) {
  test(`shadow location uses UTF-16 after ${JSON.stringify(prefix)}`, () => {
    const source = prefix + "const value = 1; function f() { const value = 2; return value; }";
    const [d] = lintSourceNative(source, { config: buildNativeConfig({ rules: { "no-shadow": "error" } }) });
    expect(d.data.shadowedLine).toBe(String(line));
    expect(d.data.shadowedColumn).toBe(String(column));
  });
}
