"use strict";
// A native rule must report the same whether or not other rules are on.
const { test, expect } = require("bun:test");
const { spawnSync } = require("node:child_process");
const { mkdtempSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const root = join(__dirname, "../..");
const { getNativeRules } = require("../../js/index");
const { Linter } = require("node:module").createRequire(join(root, "js/package.json"))("eslint");

function withFiles(files, run) {
  const cwd = mkdtempSync(join(tmpdir(), "ez-rules-alone-"));
  try {
    for (const [name, code] of Object.entries(files)) writeFileSync(join(cwd, name), code);
    return run(cwd);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
}

/** The reports of `rule` when the rules in `names` are the only ones on. */
function lint(cwd, names, rule, files) {
  writeFileSync(join(cwd, "ez.config.json"), JSON.stringify({
    categories: { correctness: "off", suspicious: "off", style: "off" },
    rules: Object.fromEntries(names.map(name => [name, "error"])),
  }));
  const { status, stdout, error } = spawnSync(join(root, "zig-out/bin/ez"), ["--lint", "--format=json", ...files], {
    cwd, encoding: "utf8", maxBuffer: 1 << 28,
  });
  if (error) throw error;
  expect([0, 1]).toContain(status);
  return JSON.parse(stdout).filter(d => d.rule === rule).map(d => `${d.file}:${d.line}:${d.column}`).sort();
}

/** The reports for `code` linted as one file and as one of two. */
function alone(rule, code, ext) {
  const files = { [`a.${ext}`]: code, [`b.${ext}`]: code };
  return withFiles(files, cwd => [lint(cwd, [rule], rule, [`a.${ext}`]), lint(cwd, [rule], rule, Object.keys(files))]);
}

// Each reads the writes to a variable.
const cases = {
  "no-unassigned-vars": ["let x; console.log(x);", "let x; x = 1; console.log(x);"],
  "no-loop-func": ["var i; while (i) { (function () { i; }); i++; }"],
  "no-shadow-restricted-names": ["var undefined; undefined = 1;", "var undefined;"],
  "for-direction": ["let s = 1; s = -1; for (let i = 0; i < 10; i -= s) {}", "let s = 1; for (let i = 0; i < 10; i -= s) {}"],
  "no-invalid-regexp": ['let R = RegExp; R = Foo; R("[");'],
  "no-misleading-character-class": ['let p = "[👍]"; p = "a"; new RegExp(p);', 'let p = "[👍]"; new RegExp(p);', 'let R = RegExp; R = Foo; new R("[👍]");'],
  "no-obj-calls": ["let m = Math; m = foo; m();", "let m = Math; m();"],
  "no-useless-backreference": ['let p = "\\\\1(a)"; p = "a"; new RegExp(p);', 'let p = "\\\\1(a)"; new RegExp(p);', 'let R = RegExp; R = Foo; new R("\\\\1(a)");'],
  "no-control-regex": ['let R = RegExp; R = Foo; new R("\\x1f");'],
};

for (const [rule, codes] of Object.entries(cases)) {
  test(`${rule} on its own reports what ESLint reports`, () => {
    for (const code of codes) {
      const messages = new Linter().verify(code, { rules: { [rule]: "error" }, languageOptions: { sourceType: "module" } });
      expect(messages.filter(m => m.ruleId !== rule)).toEqual([]);
      const expected = file => messages.map(m => `${file}:${m.line}:${m.column}`);
      expect(alone(rule, code, "js")).toEqual([expected("a.js"), [...expected("a.js"), ...expected("b.js")]]);
    }
  });
}

test("type-aware rules on their own do not take a reassigned variable for a constant", () => {
  expect(alone("no-unnecessary-condition", "declare const o: { a: { x: 1 }; b?: { x: 1 } }; let k = 'a'; k = 'b'; o[k]?.x;", "ts")).toEqual([[], []]);
  expect(alone("prefer-string-starts-ends-with", "declare const s: string; let re = /^bar/; re = /x/; re.test(s);", "ts")).toEqual([[], []]);
});

// Catches a rule that reads what ez only computes for some rules: no-unused-vars
// has everything computed. The files are ESLint's own cases, so not every rule
// of a plugin reports in them.
test("every native rule reports the same when it is the only rule", () => {
  const all = [
    ...require("../fixtures/native-messages/eslint-cases.json"),
    ...require("../fixtures/no-unused-vars/eslint-cases.json"),
  ];
  const files = Object.fromEntries(all.map((c, i) => [`${i}.${c.lang ?? (c.languageOptions?.parserOptions?.ecmaFeatures?.jsx ? "jsx" : "js")}`, c.code]));
  withFiles(files, cwd => {
    const differing = [];
    let reporting = 0;
    for (const rule of getNativeRules().keys()) {
      const one = lint(cwd, [rule], rule, ["."]);
      if (one.length > 0) reporting++;
      if (rule !== "no-unused-vars" && String(one) !== String(lint(cwd, [rule, "no-unused-vars"], rule, ["."]))) differing.push(rule);
    }
    expect(differing).toEqual([]);
    expect(reporting).toBeGreaterThan(150);
  });
}, 120_000);
