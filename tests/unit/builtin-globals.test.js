"use strict";
const { test, expect } = require("bun:test");
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");
const ez = require(path.join(__dirname, "../../js/index.js"));
const api = require(path.join(__dirname, "../../js/api.js"));
const { Linter } = require("../../js/node_modules/eslint");
const CLI = path.join(__dirname, "../../zig-out/bin/ez");

// Expects the same "line:column" reports from every native entry point.
async function expectReports(expected, code, rule, { ecmaVersion, globals, sourceType = "script", extension = "js" } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-builtins-"));
  const file = path.join(dir, `a.${extension}`);
  const languageOptions = {
    sourceType,
    ...(ecmaVersion !== undefined && { ecmaVersion }),
    ...(globals && { globals }),
  };
  const rules = { [rule]: "error" };
  const options = { filename: file, sourceType, config: ez.buildNativeConfig({ rules, languageOptions }) };
  fs.writeFileSync(file, code);
  fs.writeFileSync(path.join(dir, "ez.json"), JSON.stringify({ rules, languageOptions }));
  const native = diags => diags.map(d => `${d.line}:${d.col + 1}`);
  const js = diags => diags.map(d => `${d.line}:${d.column}`);
  const byPosition = (a, b) => a.localeCompare(b, "en", { numeric: true });
  try {
    const cli = spawnSync(CLI, ["--lint", `--config=${path.join(dir, "ez.json")}`, file], { encoding: "utf8" });
    const apiConfig = { rules, languageOptions, noConfigLookup: true };
    const linted = await api.lint(file, apiConfig);
    const actual = {
      cli: [...`${cli.stdout}${cli.stderr}`.matchAll(/:(\d+:\d+): \w+(?:: .+ )?\((.+)\)$/gm)]
        .filter(m => m[2] === rule).map(m => m[1]),
      lintSourceNative: native(ez.lintSourceNative(code, options)),
      parseAndLintSource: native(ez.parseAndLintSource(code, options).diags),
      parseAndLintNative: native(ez.parseAndLintNative(file, options).diags),
      lintSource: js(await api.lintSource(code, { ...apiConfig, filename: file })),
      lint: js(linted.flatMap(r => r.diagnostics)),
    };
    for (const reports of Object.values(actual)) reports.sort(byPosition);
    expect(actual).toEqual(Object.fromEntries(Object.keys(actual).map(k => [k, expected])));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

// Each name on its own line, so a report's line says which name it is.
const names = [
  "Object", "escape", "unescape", "constructor", "JSON", "Map", "Atomics", "BigInt",
  "globalThis", "WeakRef", "Iterator", "DisposableStack",
  // Not ECMAScript builtins.
  "AsyncIterator", "console", "window", "nope",
];
const code = names.map(n => `${n};`).join("\n");
const reportsOf = (...undef) => undef.map(n => `${names.indexOf(n) + 1}:1`);
const host = ["AsyncIterator", "console", "window", "nope"];

test.each([
  [undefined, host],
  ["latest", host],
  [2026, host],
  [2025, ["DisposableStack", ...host]],
  [2021, ["Iterator", "DisposableStack", ...host]],
  [11, ["WeakRef", "Iterator", "DisposableStack", ...host]],
  [2017, ["BigInt", "globalThis", "WeakRef", "Iterator", "DisposableStack", ...host]],
  [6, ["Atomics", "BigInt", "globalThis", "WeakRef", "Iterator", "DisposableStack", ...host]],
  [5, ["Map", "Atomics", "BigInt", "globalThis", "WeakRef", "Iterator", "DisposableStack", ...host]],
  [3, ["JSON", "Map", "Atomics", "BigInt", "globalThis", "WeakRef", "Iterator", "DisposableStack", ...host]],
])("no-undef knows the builtins of ecmaVersion %s", async (ecmaVersion, undef) => {
  const expected = reportsOf(...names.filter(n => undef.includes(n)));
  await expectReports(expected, code, "no-undef", { ecmaVersion });
});

test("configured globals add and remove names", async () => {
  const globals = { Object: "off", nope: "readonly", window: "writable" };
  await expectReports(reportsOf("Object", "AsyncIterator", "console"), code, "no-undef", { globals });
});

test("no-global-assign follows the builtins of the ecmaVersion", async () => {
  await expectReports(["1:1", "2:1"], "escape = 1;\nMap = 1;", "no-global-assign");
  await expectReports(["1:1"], "escape = 1;\nMap = 1;", "no-global-assign", { ecmaVersion: 5 });
});

test("globalThis is a global from ES2020 in every entry point", async () => {
  await expectReports(["1:1"], "globalThis.alert(1);", "no-alert");
  await expectReports([], "globalThis.alert(1);", "no-alert", { ecmaVersion: 2019 });
});

test.each([
  ["no-obj-calls", "globalThis.JSON();", ["1:1"]],
  ["prefer-regex-literals", 'new globalThis.RegExp("a");\nnew globalThis["RegExp"]("a");', ["1:1", "2:1"]],
  ["prefer-exponentiation-operator", 'globalThis.Math.pow(2, 3);\nglobalThis["Math"].pow(2, 3);', ["1:1", "2:1"]],
])("%s follows globalThis availability and lexical scope", async (rule, code, reports) => {
  const configured = { ecmaVersion: 2019, globals: { globalThis: "readonly" } };
  await expectReports([], code, rule, { ecmaVersion: 2019 });
  await expectReports(reports, code, rule, configured);
  await expectReports(reports, code, rule, { ecmaVersion: 2020 });
  await expectReports([], code, rule, { ecmaVersion: 2020, globals: { globalThis: "off" } });
  await expectReports([], `function example(globalThis) {\n${code}\n}`, rule, configured);
  await expectReports([], `let globalThis;\n${code}`, rule, { ecmaVersion: 2020 });
});

const eslint = new Linter();

test.each([
  [
    "no-obj-calls",
    ["Math();", "JSON();", "Intl();", "Reflect();", "Atomics();", "globalThis.JSON();", "window.Math();"].join("\n"),
    ["Math", "JSON", "Intl", "Reflect", "Atomics", "globalThis", "window"],
  ],
  ["no-new-native-nonconstructor", "new Symbol();\nnew BigInt();", ["Symbol", "BigInt"]],
  ["symbol-description", 'Symbol();\nSymbol("name");', ["Symbol"]],
])("%s matches ESLint's global availability", async (rule, source, names) => {
  const globalsWith = setting => Object.fromEntries(names.map(name => [name, setting]));
  const enabled = globalsWith("readonly");
  const cases = [
    [3, {}, source],
    [5, {}, source],
    [2015, {}, source],
    [2020, {}, source],
    [3, enabled, source],
    [2020, globalsWith("off"), source],
    [2020, enabled, `function example(${names.join(", ")}) {\n${source}\n}`],
  ];
  if (rule === "no-obj-calls") {
    cases.push(
      [3, { globalThis: "readonly", window: "readonly" }, source],
      [2020, { JSON: "off" }, source],
      [2015, {}, "const alias = JSON;\nalias();"],
      [2015, { JSON: "off" }, "const alias = JSON;\nalias();"],
    );
  }
  for (const [ecmaVersion, globals, code] of cases) {
    const reports = eslint.verify(code, {
      languageOptions: { sourceType: "script", ecmaVersion, globals },
      rules: { [rule]: "error" },
    });
    expect(reports.every(report => report.ruleId === rule)).toBe(true);
    await expectReports(reports.map(report => `${report.line}:${report.column}`), code, rule, { ecmaVersion, globals });
  }
});

test("the builtins and globals turned off apply to other rules too", async () => {
  await expectReports(["1:12"], "globalThis.eval(\"x\");", "no-eval");
  await expectReports([], "window.eval(\"x\");", "no-eval");
  await expectReports(["1:8"], "window.eval(\"x\");", "no-eval", { globals: { window: "readonly" } });
  await expectReports(["1:1"], "Object.assign({}, a);", "prefer-object-spread");
  await expectReports([], "Object.assign({}, a);", "prefer-object-spread", { globals: { Object: "off" } });
});

const tsParser = require(require.resolve("@typescript-eslint/parser", {
  paths: [path.resolve(__dirname, "../../js")],
}));

test.each([
  ["no-obj-calls", "JSON", "JSON();", 3, "1:1", true],
  ["no-new-native-nonconstructor", "BigInt", "new BigInt();", 5, "1:5", true],
  ["symbol-description", "Symbol", "Symbol();", 2015, "1:1", false],
])("%s preserves TypeScript diagnostics and global overrides", async (rule, name, code, oldEdition, position, libIgnoresOff) => {
  const cases = [
    [oldEdition, {}, code, [position], [position]],
    [oldEdition, { [name]: "readonly" }, code, [position], [position]],
    [2020, {}, code, [position], [position]],
    [2020, { [name]: "off" }, code, libIgnoresOff ? [position] : [], []],
    [2020, { [name]: "readonly" }, `function example(${name}: any) { ${code} }`, [], []],
  ];
  if (rule === "no-obj-calls") {
    cases.push(
      [5, {}, "Reflect();", ["1:1"], []],
      [5, { Reflect: "readonly" }, "Reflect();", ["1:1"], ["1:1"]],
      [3, { globalThis: "readonly" }, "globalThis.JSON();", ["1:1"], ["1:1"]],
      [3, { globalThis: "readonly", JSON: "off" }, "globalThis.JSON();", ["1:1"], []],
    );
  }
  if (rule === "symbol-description") {
    cases.push(
      [5, {}, code, [], [position]],
      [5, { Symbol: "readonly" }, code, [position], [position]],
    );
  }
  for (const [ecmaVersion, globals, source, eslintReports, nativeReports] of cases) {
    const reports = eslint.verify(source, {
      files: ["**/*.ts"],
      languageOptions: { parser: tsParser, sourceType: "script", ecmaVersion, globals },
      rules: { [rule]: "error" },
    }, { filename: "a.ts" });
    expect(reports.every(report => report.ruleId === rule)).toBe(true);
    expect(reports.map(report => `${report.line}:${report.column}`)).toEqual(eslintReports);
    // Preserve the base native behavior where ESLint's TypeScript library
    // provides a different set of names.
    await expectReports(nativeReports, source, rule, { ecmaVersion, globals, extension: "ts" });
  }
});

test("arguments is defined at the top of a CommonJS file", async () => {
  await expectReports([], "arguments;", "no-undef", { sourceType: "commonjs" });
  await expectReports(["1:1"], "arguments;", "no-undef");
});
