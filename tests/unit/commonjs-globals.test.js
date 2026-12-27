"use strict";
const { test, expect } = require("bun:test");
const fs = require("fs");
const os = require("os");
const path = require("path");
const ez = require(path.join(__dirname, "../../js/index.js"));
const api = require(path.join(__dirname, "../../js/api.js"));

// The declaration keeps the symbol table non-empty.
const source = "require; module; exports; __dirname;\nvar a;\n";
const rules = { "no-undef": "error" };
const config = ez.buildNativeConfig({ rules });
const node = [27];
const all = [1, 10, 18, 27];

// 1-based columns of the reports from each native entry point.
async function columns(filename, sourceType) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-cjs-"));
  const file = path.join(dir, filename);
  fs.writeFileSync(file, source);
  const options = { filename, sourceType, config };
  const apiConfig = { rules, ...(sourceType && { languageOptions: { sourceType } }) };
  try {
    const linted = await api.lint(file, apiConfig);
    return [
      ez.lintSourceNative(source, options).map(d => d.col + 1),
      ez.parseAndLintSource(source, options).diags.map(d => d.col + 1),
      ez.parseAndLintNative(file, { sourceType, config }).diags.map(d => d.col + 1),
      (await api.lintSource(source, { ...apiConfig, filename })).map(d => d.column),
      linted.flatMap(r => r.diagnostics).map(d => d.column),
    ];
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test.each([
  ["a.cjs", undefined, node],
  ["a.js", "commonjs", node],
  ["a.js", undefined, all],
  ["a.cjs", "script", all],
])("CommonJS globals in %s with sourceType %s", async (filename, sourceType, expected) => {
  for (const actual of await columns(filename, sourceType)) expect(actual).toEqual(expected);
});

test("plugin rules see ESLint's CommonJS globals", async () => {
  const globals = {};
  const probe = {
    create: context => ({
      "Program:exit"(node) {
        const scope = context.sourceCode.getScope(node).upper || context.sourceCode.getScope(node);
        for (const name of ["exports", "global", "module", "require", "__dirname", "process"]) {
          const variable = scope.set.get(name);
          if (variable) globals[name] = variable.writeable;
        }
      },
    }),
  };
  await api.lintSource(source, {
    filename: "a.cjs",
    plugins: [{ prefix: "p", plugin: { rules: { probe } } }],
    rules: { "p/probe": "error" },
  });
  expect(globals).toMatchObject({ exports: true, global: false, module: false, require: false });
  expect(globals.__dirname).toBeUndefined();
});

// 1-based columns from the native source and file entry points.
async function ruleColumns(code, filename, rule, languageOptions = {}, sourceType) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-cjs-"));
  const file = path.join(dir, filename);
  fs.writeFileSync(file, code);
  const apiConfig = { rules: { [rule]: "error" }, languageOptions: { sourceType, ...languageOptions } };
  const options = {
    filename,
    sourceType,
    parserOptions: languageOptions.parserOptions,
    config: ez.buildNativeConfig({ rules: apiConfig.rules, languageOptions }),
  };
  try {
    const linted = await api.lint(file, apiConfig);
    return [
      ez.lintSourceNative(code, options).map(d => d.col + 1),
      ez.parseAndLintSource(code, options).diags.map(d => d.col + 1),
      ez.parseAndLintNative(file, options).diags.map(d => d.col + 1),
      (await api.lintSource(code, { ...apiConfig, filename })).map(d => d.column),
      linted.flatMap(r => r.diagnostics).map(d => d.column),
    ];
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

async function expectColumns(args, expected) {
  for (const actual of await ruleColumns(...args)) expect(actual).toEqual(expected);
}

test.each([
  ["let module = 2; module = 3;", "a.cjs", undefined, []],
  ["function f(require) { require = 1; }", "a.cjs", undefined, []],
  ["var global; global = 1;", "a.cjs", undefined, []],
  ["require = 1; module = 1; exports = 1; global = 1;", "a.cjs", undefined, [1, 14, 39]],
  ["function f(Object) { Object = 1; }", "a.js", "script", []],
  ["let Object; Object = 1;", "a.js", "module", []],
  ["var Object; Object = 1;", "a.js", "script", [13]],
])("no-global-assign only reports writes to globals: %s", async (code, filename, sourceType, expected) => {
  await expectColumns([code, filename, "no-global-assign", {}, sourceType], expected);
});

test("globalReturn in a script does not add the CommonJS globals", async () => {
  const languageOptions = { parserOptions: { ecmaFeatures: { globalReturn: true } } };
  await expectColumns(["require; module; exports; return;\nvar a;", "a.js", "no-undef", languageOptions, "script"], [1, 10, 18]);
});

test.each([
  ["/* global require:off */ require; module;", {}, [26]],
  ["require; module;", { globals: { require: "off" } }, [1]],
  ["/* global require */ require; module;", { globals: { require: "off" } }, []],
])("CommonJS globals can be turned off: %s %o", async (code, languageOptions, expected) => {
  await expectColumns([`${code}\nvar a;`, "a.cjs", "no-undef", languageOptions], expected);
});

test("configured globals reach the native linter", async () => {
  await expectColumns(["foo = 1;\nvar a;", "a.cjs", "no-undef", { globals: { foo: "readonly" } }], []);
  await expectColumns(["foo = 1;\nvar a;", "a.cjs", "no-global-assign", { globals: { foo: "readonly" } }], [1]);
  await expectColumns(["require = 1;\nvar a;", "a.cjs", "no-global-assign", { globals: { require: "off" } }], []);
});
