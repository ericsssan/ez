"use strict";
const { test, expect } = require("bun:test");
const fs = require("fs");
const os = require("os");
const path = require("path");
const ez = require(path.join(__dirname, "../../js/index.js"));
const api = require(path.join(__dirname, "../../js/api.js"));

// "line:column" of the reports from each native entry point.
async function reports(code, rule, globals, filename = "a.js", sourceType = "script") {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-globals-"));
  const file = path.join(dir, filename);
  fs.writeFileSync(file, code);
  const apiConfig = { rules: { [rule]: "error" }, languageOptions: { sourceType, ...(globals && { globals }) } };
  const options = {
    filename,
    sourceType,
    config: ez.buildNativeConfig({ rules: apiConfig.rules, languageOptions: { globals } }),
  };
  const native = diags => diags.map(d => `${d.line}:${d.col + 1}`);
  const js = diags => diags.map(d => `${d.line}:${d.column}`);
  try {
    const linted = await api.lint(file, apiConfig);
    return [
      native(ez.lintSourceNative(code, options)),
      native(ez.parseAndLintSource(code, options).diags),
      native(ez.parseAndLintNative(file, options).diags),
      js(await api.lintSource(code, { ...apiConfig, filename })),
      js(linted.flatMap(r => r.diagnostics)),
    ];
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

async function expectReports(expected, ...args) {
  for (const actual of await reports(...args)) expect(actual).toEqual(expected);
}

const foo = ["2:1"], both = ["2:1", "2:6"], bar = ["2:6"];

test.each([
  // Only block comments hold directives.
  ["var s = '/* global foo, bar */';", undefined, both],
  ["var s = `/* global foo, bar */`;", undefined, both],
  ["// /* global foo, bar */", undefined, both],
  ["var r = /[/*] global foo, bar /;", undefined, both],
  // The list ends at ` -- `.
  ["/* global bar -- foo */", undefined, foo],
  // White space around the colon.
  ["/* global foo : off, bar : writable */", { foo: "readonly" }, foo],
  // A comment overrides the config, and the last one wins.
  ["/* global foo */", { foo: "off", bar: "off" }, bar],
  ["/* global foo:off */ /* global foo */", undefined, bar],
  ["/* global foo */ /* global foo:off */", undefined, both],
  // A setting ESLint rejects declares nothing.
  ["/* global foo:bogus, bar */", undefined, foo],
  ["var x;", { foo: null, bar: null }, []],
])("global directives and settings: %s %o", async (head, globals, expected) => {
  await expectReports(expected, `${head}\nfoo; bar;`, "no-undef", globals);
});

test("comment-like JSX text is not a directive", async () => {
  await expectReports(both, "var el = <p>/* global foo, bar */</p>;\nfoo; bar;", "no-undef", undefined, "a.jsx");
  await expectReports(bar, "var el = <p>{/* global foo */}</p>;\nfoo; bar;", "no-undef", undefined, "a.jsx");
});

test.each([
  ["interface Object {} Object = 1;", "module", ["1:21"]],
  ["type String = 1; String = 1;", "module", ["1:18"]],
  ["declare global { var String: any } export {}; String = 1;", "module", ["1:47"]],
  ["function f() { type Math = 1; Math = 1; }", "script", ["1:31"]],
  ["let Math; function f() { interface Math {} Math = 1; }", "module", []],
  ["declare global { var String: any } var String: any; String = 1;", "module", []],
])("no-global-assign looks past type declarations: %s", async (code, sourceType, expected) => {
  await expectReports(expected, code, "no-global-assign", undefined, "a.ts", sourceType);
});

test("no-new-object reports a global that is turned off", async () => {
  await expectReports(["1:1"], "new Object();", "no-new-object", { Object: "off" });
  await expectReports(["1:25"], "/* global Object:off */ new Object();", "no-new-object");
});

test("no-implied-eval skips globalThis when it is turned off", async () => {
  await expectReports([], "globalThis.setTimeout('a');", "no-implied-eval", { globalThis: "off" });
});
