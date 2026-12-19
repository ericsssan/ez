"use strict";

const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("bun:test");
const { lintSource } = require("../../js/api");
const { getNativeRules, lintSourceNative, sourceTypeForFile } = require("../../js/index");
const { getNativeMessageTemplate } = require("../../js/load-plugin");

function checkHydration(native, hydrated, filename) {
  const location = `${filename}:${native.line}:${native.col + 1} ${native.ruleName}/${native.messageId}`;
  assert.equal(hydrated.ruleId, native.ruleName, location);
  assert.equal(hydrated.messageId, native.messageId, location);
  assert.equal(hydrated.line, native.line, location);
  assert.equal(hydrated.column, native.col + 1, location);
  assert.equal(hydrated.endLine, native.endLine, location);
  assert.equal(hydrated.endColumn, native.endCol + 1, location);
  assert.deepEqual(hydrated.fix, native.fix, location);

  const template = getNativeMessageTemplate(native.ruleName, native.messageId);
  if (template == null) return false;
  // Inspect placeholders in the original template so an interpolated value
  // can contain literal braces, including text identical to a placeholder.
  let interpolated = false;
  const expected = template.replace(/\{\{\s*(\w+)\s*\}\}/g, (token, key) => {
    interpolated = true;
    assert.ok(Object.hasOwn(native.data ?? {}, key), `${location} missing data for ${token}`);
    return native.data[key];
  });
  assert.equal(hydrated.message, expected, location);
  return interpolated;
}

// Fixed JS and TSX samples keep this test bounded. It enables the entire
// binding registry, but exercises only reports reached with default options
// in these files. The placeholder check covers diagnostics with known message
// templates. A template can interpolate literal braces from the source.
for (const fixture of ["react-dom.js", "app-render.tsx", "jquery.js", "lodash.js"]) {
  test(`registered native rules hydrate messages on ${fixture}`, async () => {
    const names = [...getNativeRules().keys()];
    assert.ok(names.length > 0, "native rule registry is empty");
    const rules = Object.fromEntries(names.map(name => [name, "error"]));
    // Supply descriptors for native rules that have no core JS descriptor,
    // so config resolution can dispatch every registered rule to the binding.
    const corePlugins = names.map(name => ({ meta: { name } }));
    const filename = join(__dirname, "../../bench/fixtures", fixture);
    const source = readFileSync(filename, "utf8");
    const hydrated = await lintSource(source, { filename, rules, corePlugins, noConfigLookup: true });
    const fatal = hydrated.find(d => d.fatal);
    assert.ok(!fatal, fatal?.message);
    const native = lintSourceNative(source, { filename, rules, sourceType: sourceTypeForFile(filename) })
      .sort((a, b) => a.line - b.line || a.col - b.col);
    assert.equal(hydrated.length, native.length);
    let templated = 0;
    for (const [i, diagnostic] of native.entries()) {
      if (checkHydration(diagnostic, hydrated[i], fixture)) templated++;
    }
    assert.ok(templated > 0, `no interpolated native diagnostics on ${fixture}`);
  });
}

test("public hydration renders native messages on angular-classes.ts with legacy decorators", async () => {
  const fixture = "angular-classes.ts";
  const filename = join(__dirname, "../../bench/fixtures", fixture);
  const source = readFileSync(filename, "utf8");
  const rules = { "accessor-pairs": "error", "no-redeclare": "error" };
  const parserOptions = { experimentalDecorators: true };
  const hydrated = await lintSource(source, {
    filename, rules, languageOptions: { parserOptions }, noConfigLookup: true,
  });
  const fatal = hydrated.find(d => d.fatal);
  assert.ok(!fatal, fatal?.message);
  const native = lintSourceNative(source, { filename, rules, sourceType: sourceTypeForFile(filename), parserOptions })
    .sort((a, b) => a.line - b.line || a.col - b.col);

  assert.equal(native.length, 27);
  assert.equal(hydrated.length, native.length);
  for (const [i, diagnostic] of native.entries()) {
    assert.ok(checkHydration(diagnostic, hydrated[i], fixture));
    assert.equal(hydrated[i].fix, undefined);
  }

  assert.deepEqual(hydrated.filter(d => d.ruleId === "accessor-pairs").map(d => d.message), [
    "Getter is not present for class setter 'ngIf'.",
    "Getter is not present for class setter 'ngIfThen'.",
    "Getter is not present for class setter 'ngIfElse'.",
    "Getter is not present for class setter 'ngForOf'.",
    "Getter is not present for class setter 'ngForTemplate'.",
    "Getter is not present for class setter 'ngSwitch'.",
  ]);
  assert.deepEqual(hydrated[0], {
    ruleId: "accessor-pairs", messageId: "missingGetterInClass", severity: 2,
    message: "Getter is not present for class setter 'ngIf'.",
    line: 12011, column: 3, endLine: 12011, endColumn: 11, fix: undefined,
  });
  assert.deepEqual(hydrated.find(d => d.ruleId === "no-redeclare"), {
    ruleId: "no-redeclare", messageId: "redeclared", severity: 2,
    message: "'UploadedFile' is already defined.",
    line: 17653, column: 17, endLine: 17653, endColumn: 29, fix: undefined,
  });
});

test("hydration preserves placeholder-shaped text in native message data", async () => {
  const source = 'const value = { "{{prevName}}": 1, z: 2 };';
  const rules = { "sort-keys": "error" };
  const native = lintSourceNative(source, { rules });
  const hydrated = await lintSource(source, { rules, noConfigLookup: true });
  assert.equal(native.length, 1);
  assert.equal(hydrated.length, 1);
  assert.ok(checkHydration(native[0], hydrated[0], "<input>"));
  assert.equal(hydrated[0].message, "Expected object keys to be in ascending order. 'z' should be before '{{prevName}}'.");
});

const publicCases = [
  ["logical-assignment-operators", "let x; x = x || a; x && (x = b); x = x ?? c;", [
    ["assignment", "Assignment (=) can be replaced with operator assignment (||=)."],
    ["logical", "Logical expression can be replaced with an assignment (&&=)."],
    ["assignment", "Assignment (=) can be replaced with operator assignment (??=)."],
  ]],
  ["logical-assignment-operators", "let x; if (x) x = a; if (!x) x = b; if (x == null) x = c;", [
    ["if", "'if' statement can be replaced with a logical operator assignment with operator &&=."],
    ["if", "'if' statement can be replaced with a logical operator assignment with operator ||=."],
    ["if", "'if' statement can be replaced with a logical operator assignment with operator ??=."],
  ], ["always", { enforceForIfStatements: true }]],
  ["logical-assignment-operators", "let x; x ??= y;", [
    ["unexpected", "Unexpected logical operator assignment (??=) shorthand."],
  ], ["never"]],
  ["consistent-this", "let self; let that = this; let alias; alias = this; alias = 1;", [
    ["aliasNotAssignedToThis", "Designated alias 'self' is not assigned to 'this'."],
    ["unexpectedAlias", "Unexpected alias 'that' for 'this'."],
    ["aliasNotAssignedToThis", "Designated alias 'alias' is not assigned to 'this'."],
  ], ["self", "alias"]],
  ["consistent-this", String.raw`const \u0078 = this;`, [
    ["unexpectedAlias", "Unexpected alias 'x' for 'this'."],
  ]],
  ["no-bitwise", "let value = ~mask; value >>>= 2; value = value & mask;", [
    ["unexpected", "Unexpected use of '~'."],
    ["unexpected", "Unexpected use of '>>>='."],
    ["unexpected", "Unexpected use of '&'."],
  ]],
  ["array-callback-return", "xs.filter(function keep(x) { if (x) return true; }); xs.map(() => {});", [
    ["expectedAtEnd", "Array.prototype.filter() expects a value to be returned at the end of function 'keep'."],
    ["expectedInside", "Array.prototype.map() expects a return value from arrow function."],
  ]],
  ["array-callback-return", String.raw`xs.filter(function \u0066(x) { if (x) return true; });`, [
    ["expectedAtEnd", "Array.prototype.filter() expects a value to be returned at the end of function 'f'."],
  ]],
  ["array-callback-return", "Array.from(xs, function pick() { return; }); Array.fromAsync(xs, async () => {});", [
    ["expectedReturnValue", "Array.from() expects a return value from function 'pick'."],
    ["expectedInside", "Array.fromAsync() expects a return value from async arrow function."],
  ]],
  ["array-callback-return", "xs.forEach(x => x); xs.forEach(function visit(x) { return x; });", [
    ["expectedNoReturnValue", "Array.prototype.forEach() expects no useless return value from arrow function."],
    ["expectedNoReturnValue", "Array.prototype.forEach() expects no useless return value from function 'visit'."],
  ], [{ checkForEach: true }]],
  ["no-loop-func", String.raw`for (var \u0069 = 0, j = 0; \u0069 < 5; \u0069++, j++) callbacks.push(() => j + \u0069 + j);`, [
    ["unsafeRefs", "Function declared in a loop contains unsafe references to variable(s) 'j', 'i'."],
  ]],
  ["dot-notation", "item['value']; item?.[`other`]; item[true]; item[null];", [
    ["useDot", '["value"] is better written in dot notation.'],
    ["useDot", "[`other`] is better written in dot notation."],
    ["useDot", "[true] is better written in dot notation."],
    ["useDot", "[null] is better written in dot notation."],
  ]],
  ["dot-notation", "item.class; item['class'];", [
    ["useBrackets", ".class is a syntax error."],
  ], [{ allowKeywords: false }]],
  ["accessor-pairs", String.raw`class C {
    set ngIf(value) {}
    static set ["{{name}}"](value) {}
    set [symbol](value) {}
    set #hidden(value) {}
    get \u006Eame() {}
  }`, [
    ["missingGetterInClass", "Getter is not present for class setter 'ngIf'."],
    ["missingGetterInClass", "Getter is not present for class static setter '{{name}}'."],
    ["missingGetterInClass", "Getter is not present for class setter."],
    ["missingGetterInClass", "Getter is not present for class private setter #hidden."],
    ["missingSetterInClass", "Setter is not present for class getter 'name'."],
  ], [{ getWithoutSet: true }]],
  ["accessor-pairs", String.raw`const o = { set ["a\u0062"](value) {} };`, [
    ["missingGetterInObjectLiteral", "Getter is not present for setter 'ab'."],
  ]],
  ["accessor-pairs", "interface Input { set value(v: string); }", [
    ["missingGetterInType", "Getter is not present for type setter 'value'."],
  ], [{ enforceForTSTypes: true }], "input.ts"],
  ["no-redeclare", String.raw`var x; var x; var \u0079; var \u0079;`, [
    ["redeclared", "'x' is already defined."],
    ["redeclared", "'y' is already defined."],
  ]],
];

for (const [rule, source, expected, options = [], filename] of publicCases) {
  test(`public hydration renders ${rule} data from ${source}`, async () => {
    const diagnostics = await lintSource(source, { filename, rules: { [rule]: ["error", ...options] }, noConfigLookup: true });
    assert.deepEqual(diagnostics.map(({ ruleId, messageId, message }) => [ruleId, messageId, message]),
      expected.map(([messageId, message]) => [rule, messageId, message]));
  });
}

const descriptorCases = [
  {
    ruleId: "no-zero-fractions",
    source: "const fraction = 1.00;\nconst dangling = 2.;",
    filename: "input.js",
    expected: [
      {
        messageId: "zero-fraction", message: "Don't use a zero fraction in the number.",
        line: 1, column: 19, endLine: 1, endColumn: 22,
      },
      {
        messageId: "dangling-dot", message: "Don't use a dangling dot in the number.",
        line: 2, column: 19, endLine: 2, endColumn: 20,
      },
    ],
  },
  {
    ruleId: "no-explicit-any",
    source: "let value: any;",
    filename: "input.ts",
    expected: [
      {
        messageId: "unexpectedAny", message: "Unexpected any. Specify a different type.",
        line: 1, column: 12, endLine: 1, endColumn: 15,
      },
    ],
  },
];

for (const { ruleId, source, filename, expected } of descriptorCases) {
  test(`public hydration renders ${ruleId} messages when opted in via a descriptor`, async () => {
    const config = { filename, rules: { [ruleId]: "error" }, noConfigLookup: true };
    assert.deepEqual(await lintSource(source, config), []);

    const diagnostics = await lintSource(source, { ...config, corePlugins: [{ meta: { name: ruleId } }] });
    assert.deepEqual(diagnostics, expected.map(d => ({ ...d, ruleId, severity: 2, fix: undefined })));
  });
}
