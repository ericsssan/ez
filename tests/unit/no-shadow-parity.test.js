"use strict";
const { test, expect } = require("bun:test");
const path = require("path");
const js = path.join(__dirname, "../../js");
const { lintSourceNative, buildNativeConfig } = require(path.join(js, "index.js"));
// The ESLint and parser that js/package-lock.json pins.
const fromJs = require("module").createRequire(path.join(js, "package.json"));
const { Linter } = fromJs("eslint");
const tsParser = fromJs("@typescript-eslint/parser");

const linter = new Linter({ configType: "flat" });
const report = d => [d.line, d.column, d.messageId, Number(d.data.shadowedLine), Number(d.data.shadowedColumn)].join(":");

function compare(code, { lang = "ts", options = {}, sourceType = "module" } = {}) {
  const rules = { "no-shadow": ["error", options] };
  const filename = `a.${lang === "dts" ? "d.ts" : lang}`;
  const expected = linter.verify(code, [{
    files: ["**/*.js", "**/*.ts"],
    languageOptions: { sourceType, ...(lang !== "js" && { parser: tsParser }) },
    rules,
  }], { filename });
  expect(expected.filter(m => m.fatal)).toEqual([]);
  const actual = lintSourceNative(code, { lang, filename, sourceType, config: buildNativeConfig({ rules, languageOptions: { sourceType } }) });
  const oracle = expected.map(m => {
    // ESLint keeps the data inside the message only.
    const [, line = 0, column = 0] = m.message.match(/line (\d+) column (\d+)/) ?? [];
    return [m.line, m.column, m.messageId, Number(line), Number(column)].join(":");
  });
  const native = actual.filter(d => d.ruleName === "no-shadow")
    .map(d => report({ ...d, column: d.col + 1, data: { shadowedLine: 0, shadowedColumn: 0, ...d.data } }));
  expect(native.sort()).toEqual(oracle.sort());
  return oracle.length;
}

// Each group holds code ESLint reports and code it accepts.
const groups = {
  "switch cases": {
    reported: [
      "class K {} switch (1) { case 1: class K {} K; }",
      "class K {} switch (1) { case 1: function K() {} }",
      "let K; switch (K) { case 1: class K {} break; default: K; }",
    ],
    accepted: ["switch (x) { case 1: class K {} K; }", "switch (x) { case 1: let K; break; case 2: { let k; } }"],
  },
  "declare global": {
    reported: [
      "let A; function getGlobal(): typeof global { const A = 1; return global; }",
      "let A; function f(): global { const A = 1 }",
      "let A; class C { m(): global { const A = 1 } }",
      "let A; x?.global\n{ const A = 1 }",
      "let A; y = z as global\n{ const A = 1 }",
      "let A; function f() { return global\n{ const A = 1 } }",
      "let A; let v: typeof global\n{ const A = 1 }",
      "let A; switch (1) { case 1: x = global\n{ const A = 1 } }",
      "let A; namespace global { const A = 1 }",
      "let A; declare module global { const A: number }",
      "function A() {} function f() { let A; }", "let A; declare module \"m\" { const A: number }",
    ],
    accepted: [
      "let A; global { const A: number }",
      "let A; export declare global { const A: number }",
      "let A; declare module \"m\" { global { const A: number } }",
      "let A; x = 1\nglobal { const A: number }",
      "let A; switch (1) { case 1: global { const A = 1 } }",
      "function A() {} declare global { function A(): void }",
      "import { A } from \"a\"; declare global { function A(): void }",
      "let A; declare global { const A: number }",
      "class A {} declare global { class A {} }",
      "declare global { var A: number } function f() { let A; }",
    ],
  },
  "signatures without a body": {
    reported: [
      "let f = 1; { function f(a) {} }",
      "let a; class C { m(a: string): void; m(a: any) {} }",
      "let a; function f(a: string): void; function f(a: any) {}",
    ],
    accepted: [
      "let A = 1; { declare function A(): void; } A;",
      "let f = 1; { function f(a: string): void; function f(a: any) {} }",
      "{ function f(a: string): void; function f(a: number): void; function f(a: any) {} }",
      "let a; abstract class C { abstract m(a: string): void; }",
      "let a; declare class C { m(a: string): void; }",
    ],
  },
  "namespaces": {
    reported: [
      "const Foo = 1; function f() { namespace Foo.Bar { const Foo = 2 } }",
      "namespace N {} { class N {} }",
      "namespace A {} function f() { let A; }",
      "let A = 1; { namespace A {} }",
      "let A; namespace N { let A; }",
    ],
    accepted: [
      "const Foo = 1; function f() { namespace Foo.Bar {} }",
      "namespace Foo {} { namespace Foo.Bar.Baz {} }",
      "type A = 1; { namespace A {} }", "namespace A {} { type A = 1 }", "namespace N { let a; } let b;",
    ],
  },
  "type imports": {
    reported: [
      "import type * as X from \"m\"; function f() { type X = 1 }",
      "import type { X } from \"m\"; declare module \"other\" { interface X {} }",
    ],
    accepted: [
      "import type * as X from \"m\"; function f() { const X = 1 }",
      "import type X from \"m\"; declare module \"m\" { interface X {} }",
      "import type { X } from \"m\"; declare module \"m\" { interface X {} }",
      "import type X = require(\"x\"); function f() { let X; }",
    ],
  },
  "one report per variable": {
    reported: [
      "let a; function f() { var a; var a; }",
      "let a; function f(a) { var a; }",
      "let A; function f() { enum A {} enum A {} }",
    ],
    accepted: ["var a; var a;"],
  },
  "function expression names": {
    reported: ["var f = function a() { let a; };", "var f = function a(a) {};"],
    accepted: ["var a = function a() {};", "var A = class A {};"],
  },
};

for (const [name, { reported, accepted }] of Object.entries(groups)) {
  test(`no-shadow matches ESLint: ${name}`, () => {
    for (const code of reported) expect(compare(code)).toBeGreaterThan(0);
    for (const code of accepted) expect(compare(code)).toBe(0);
  });
}

test("no-shadow matches ESLint: script files and options", () => {
  expect(compare("class K {} switch (1) { case 1: class K {} K; }", { lang: "js", sourceType: "script" })).toBe(1);
  const overload = "{ let f; } function f(a: string): void; function f(a: any) {}";
  expect(compare(overload)).toBe(0);
  expect(compare(overload, { options: { hoist: "all" } })).toBe(1);
  expect(compare("let a; declare function f(a: number): void;", { options: { ignoreFunctionTypeParameterNameValueShadow: false } })).toBe(1);
});

test("no-shadow matches ESLint: type imports with ignoreTypeValueShadow off", () => {
  const options = { ignoreTypeValueShadow: false };
  expect(compare("import type * as X from \"m\"; function f() { const X = 1 }", { options })).toBe(1);
  expect(compare("import type * as X from \"m\"; declare module \"m\" { interface X {} }", { options })).toBe(0);
});

test("no-shadow matches ESLint: definition files", () => {
  expect(compare("declare const A: number; declare namespace N { const A: number }", { lang: "dts" })).toBe(1);
  expect(compare("declare const A: number; declare namespace N { declare const A: number }", { lang: "dts" })).toBe(0);
  expect(compare("declare const A: number; declare namespace N { export declare abstract class A {} }", { lang: "dts" })).toBe(0);
});
