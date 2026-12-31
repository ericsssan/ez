"use strict";
const { test, expect } = require("bun:test");
const path = require("path");
const js = path.join(__dirname, "../../js");
const { lintSourceNative, buildNativeConfig } = require(path.join(js, "index.js"));
const { lintSource } = require(path.join(js, "api.js"));
const { renderNativeMessage } = require(path.join(js, "native-message.js"));
const templates = require("../../scripts/eslint-message-templates.json")["no-unused-vars"];
// The ESLint and parser that js/package-lock.json pins.
const fromJs = require("module").createRequire(path.join(js, "package.json"));
const { Linter } = fromJs("eslint");
const tsParser = fromJs("@typescript-eslint/parser");
// The cases of ESLint 10.16.0's tests/lib/rules/no-unused-vars.js (MIT), with
// the number of errors. Four are left out: there a second rule marks the
// variables as used, which no JavaScript rule can do for a native one.
const upstream = require("../fixtures/no-unused-vars/eslint-cases.json");

const linter = new Linter({ configType: "flat" });

function compare(code, { lang = "js", options = [], severity = "error", languageOptions = {} } = {}) {
  const rules = { "no-unused-vars": [severity, ...options] };
  const filename = `a.${lang === "dts" ? "d.ts" : lang}`;
  languageOptions = { sourceType: "module", ...languageOptions };
  const jsx = lang === "jsx" || lang === "tsx";
  const expected = linter.verify(code, [{
    files: ["**/*.*"],
    linterOptions: { reportUnusedDisableDirectives: "off" },
    languageOptions: {
      ...languageOptions,
      ...(jsx && { parserOptions: { ecmaFeatures: { jsx: true } } }),
      ...(/ts/.test(lang) && { parser: tsParser }),
    },
    rules,
  }], { filename });
  expect(expected.filter(m => m.ruleId !== "no-unused-vars")).toEqual([]);
  const actual = lintSourceNative(code, {
    lang, filename, sourceType: languageOptions.sourceType, config: buildNativeConfig({ rules, languageOptions }),
  }).filter(d => d.ruleName === "no-unused-vars");
  const position = (a, b) => a.line - b.line || a.column - b.column || (a.message < b.message ? -1 : 1);
  expect(actual.map(d => ({
    line: d.line,
    column: d.col + 1,
    severity: d.severity,
    messageId: d.messageId,
    message: renderNativeMessage(templates[d.messageId], d.data),
  })).sort(position)).toEqual(expected.map(({ line, column, severity, messageId, message }) =>
    ({ line, column, severity, messageId, message })).sort(position));
  return expected.length;
}

test("upstream cases", () => {
  for (const { code, options, languageOptions = {}, errors } of upstream) {
    const lang = languageOptions.parserOptions?.ecmaFeatures?.jsx ? "jsx" : "js";
    // The defaults of upstream's rule tester.
    const reported = compare(code, { lang, options, languageOptions: { ecmaVersion: 5, sourceType: "script", ...languageOptions } });
    expect([code, reported]).toEqual([code, errors]);
  }
});

/** Each entry is code, or code and `compare` options; `count` is the total. */
function group(name, count, entries, common) {
  test(name, () => {
    let total = 0;
    for (const entry of entries) {
      const [code, settings] = Array.isArray(entry) ? entry : [entry];
      total += compare(code, { ...common, ...settings });
    }
    expect(total).toBe(count);
  });
}

group("exported names", 3, [
  "export const a = 1; export function f() {} export class C {} export default function g() {}",
  "const a = 1, b = 2; export { a };",
  "export const { a, b: [c] } = q; const { d } = q;",
  "import a, { b } from 'c'; export { b };",
]);

group("exported comments", 6, [
  "/* exported a, b */ var a, b, c;",
  "/* exported f */ function f() {} function g() {}",
  "// exported a\nvar a;",
  "/* exported a */ function f() { var a; } f();",
  ["/* exported a */ var a;", { languageOptions: { sourceType: "module" } }],
  ["/* exported a */ var a;", { languageOptions: { sourceType: "commonjs" } }],
], { languageOptions: { sourceType: "script" } });

group("global comments", 4, [
  "/* global a, b:writable, c */ b;",
  "/* globals a\n b */ function f(b) { return b; } f(a);",
  "/* global a:off, x */ x;",
  "/* global a */ a = 1;",
], { languageOptions: { sourceType: "script" } });

group("self-references", 5, [
  "function f() { f(); }",
  "const f = () => f();",
  "const f = function () { return f; }; const g = function g() { g(); }; g();",
  "class C { m() { return C; } }",
  "let a = 0; a = a + 1; let b = 0; b = b + 1; q(b);",
  "function a() { b(); } function b() { a(); }",
  "let timer; timer = setTimeout(() => clearTimeout(timer));",
]);

group("write-only variables", 12, [
  "let a; a = 1; a = 2;",
  "let a = 0; a++; let b = 0; q(b++); let c = 0; c += 1; let d; q(d = 1);",
  "let a; (a) = 1; let b = 0; (b)++; let c = 0; ((c)) += 1;",
  "let a; for (a of q) {} for (const b in q) {}",
  "let a; [a] = q; ({ a } = q);",
  "let a; function f() { a = 1; } f();",
  "for (const a in q) return_(a); let s = ''; for (const c of q) s += c;",
]);

group("parameters", 6, [
  "export function f(a, b, c) { return b; }",
  "export function f(a, b, c) { return c; }",
  "export function f({ a, b }, c = 1, ...d) { return c; }",
  "export const o = { set x(v) {} }; export class C { set y(v) {} }",
  ["export function f(a, b, c) { return b; }", { options: [{ args: "all" }] }],
  ["export function f(a, b, c) { return b; }", { options: [{ args: "none" }] }],
  "export function f(a) { function a() {} return a; }",
  "export function f(a, async) { return async; }",
]);

group("caught errors", 6, [
  "try {} catch (e) {}",
  "try {} catch { q(); }",
  "try {} catch (e) { var e = 1; }",
  "try {} catch (e) { { var e = 1; } q(e); }",
  "try {} catch (e) { var e = 1; q(() => e); } q(e);",
  "try {} catch (e) { for (var e of q); }",
  ["try {} catch (e) {}", { options: [{ caughtErrors: "none" }] }],
]);

group("other options", 16, [
  ["let a; { let b; } function f() { let c; }", { options: ["local"], languageOptions: { sourceType: "script" } }],
  ["let a; { let b; }", { options: [{ vars: "local" }], languageOptions: { sourceType: "script" } }],
  ["let _a, b; try {} catch (_e) {} export function f(_c, d) {}", { options: [{ varsIgnorePattern: "^_", argsIgnorePattern: "^_" }] }],
  ["try {} catch (_e) {} try {} catch (e) {}", { options: [{ caughtErrorsIgnorePattern: "^_" }] }],
  ["const [_a, b] = q; let _c;", { options: [{ destructuredArrayIgnorePattern: "^_" }] }],
  ["const { a, ...rest } = q; q(rest);", { options: [{ ignoreRestSiblings: true }] }],
  ["const { a, ...rest } = q; q(rest);"],
  ["class A { static {} } class B {}", { options: [{ ignoreClassWithStaticInitBlock: true }] }],
  ["using a = q(); const b = q();", { options: [{ ignoreUsingDeclarations: true }], languageOptions: { ecmaVersion: 2026 } }],
  ["let _a = 1; q(_a); export function f(_b) { return _b; }", { options: [{ reportUsedIgnorePattern: true, varsIgnorePattern: "^_", argsIgnorePattern: "^_" }] }],
  ["let é, a1, b, $; ", { options: [{ varsIgnorePattern: "^(?:é|\\w\\d|\\$)$" }] }],
  ["let ab, ba, aab;", { options: [{ varsIgnorePattern: "(?<!a)b|^a{2}(?=b)" }] }],
]);

group("disable comments", 3, [
  "// eslint-disable-next-line no-unused-vars\nlet a;\nlet b;",
  "let a; // eslint-disable-line\nlet b; // eslint-disable-line no-undef",
  "/* eslint-disable no-unused-vars */ let a; /* eslint-enable no-unused-vars */ let b;",
  "/* eslint no-unused-vars: off */ let a;",
  "/* eslint-disable */ let a;",
]);

test("the comments of typescript-eslint's rule do not apply", () => {
  const code = "// eslint-disable-next-line @typescript-eslint/no-unused-vars\nlet a;";
  const config = buildNativeConfig({ rules: { "no-unused-vars": "error" } });
  expect(lintSourceNative(code, { lang: "js", filename: "a.js", config }).map(d => d.ruleName)).toEqual(["no-unused-vars"]);
  const other = buildNativeConfig({ rules: { "@typescript-eslint/no-unused-vars": "error" } });
  expect(lintSourceNative("let a;", { lang: "ts", filename: "a.ts", config: other })).toEqual([]);
});

group("options in comments", 6, [
  "/* eslint no-unused-vars: [2, { args: all }] */ export function f(a, b) { return b; }",
  "/* eslint no-unused-vars: ['error', { \"varsIgnorePattern\": \"^\\\\w$\" }] */ let a, bc;",
  "/* eslint no-unused-vars: [error, {varsIgnorePattern: '^_', args: none}] */ let _a, b; export function f(c) {}",
  // Without options in the comment, those of the config stay.
  "/* eslint no-unused-vars: warn */ let xa, b; export function f(c) {}",
  "/* eslint quotes: 0 no-unused-vars: [2, \"local\"] */ let xa;",
], { options: [{ varsIgnorePattern: "^x", caughtErrors: "none" }] });

group("severity", 2, [
  ["let a;", { severity: "warn" }], ["let a;", { severity: 2 }], ["let a;", { severity: "off" }],
]);

group("names that es-parser reads as keywords", 2, [
  "import async from 'async'; async.each();",
  "let async = q; async(1);",
  "let async = q; { let async = 1; async + 1; }",
  "let async; async = 1;",
]);

test("long chains take linear time", () => {
  const config = buildNativeConfig({ rules: { "no-unused-vars": "error" } });
  const chain = Array(60000).fill("a").join(" + ");
  const reports = lintSourceNative(`function a() { return ${chain}; } { let a; a = ${chain}; }`, { lang: "js", filename: "a.js", config });
  expect(reports.filter(d => d.ruleName === "no-unused-vars").map(d => d.messageId)).toEqual(["unusedVar", "unusedVar"]);
});

for (const lang of ["jsx", "tsx"]) group(`components with uncommon names in .${lang}`, 3, [
  "const _Icon = () => null; export default () => <_Icon />;",
  "const $ = () => null, É = $; export default () => <$><É /></$>;",
  "const _a = {}; export default () => <_a.b />;",
  "function _F() { return <_F />; }",
  "const _A = 1; export default _A => <p _A={1}><_A></_A></p>;",
  "let _x; export default () => <p _x={1} />;",
], { lang });

group("JSX", 2, [
  "import { A, B } from 'c'; export const d = <A />;",
  "const React = q; export const d = <p />;",
  "export const g = ({ a, b }) => <p>don't {a} \"{b}\"</p>;",
], { lang: "jsx" });

test("a file with a syntax error has no reports", () => {
  const config = buildNativeConfig({ rules: { "no-unused-vars": "error" } });
  expect(lintSourceNative("let a = <b>{c}</b>; let d;", { lang: "js", filename: "a.js", config })
    .filter(d => d.ruleName === "no-unused-vars")).toEqual([]);
});

group("namespaces with a dotted name", 5, [
  "class Shape {}\nnamespace Shape.Utils { export const x = 1 }\nnew Shape();",
  "function f() {} namespace f.g { export const x = 1 } f();",
  "const api = {}; namespace api.v1 { export const x = 1 } export default api;",
  "import { Models } from 'm'; declare namespace Models.User { const a: 1 } export type T = Models;",
  "namespace M { export const d = 1 } namespace M.P { M.d }",
  "class S {} export function g() { namespace S.U {} return S; }",
  "class S {} namespace S.U { export const x = 1 }",
  "namespace M { export const d = 1 } namespace M.P { export const a = 1 }",
  "class S {} { class S {} namespace S.U {} new S(); }",
  "namespace Q.R { export const x = 1; const y = 2 } Q.R.x;",
], { lang: "ts" });

group("React in a type-only import", 2, [
  "import type React from 'react'; export const a = <p />;",
  "import type * as React from 'react'; export const a = <></>;",
  "import { type React } from 'react'; export const a = () => <A.b />;",
  "import type React from 'react'; export const a = 1;",
  "import type React from 'react'; export const a = React => <p />;",
], { lang: "tsx" });

group("parameters named like a type parameter", 11, [
  "export function pipe<fn>(fn: fn) {}",
  "export function pipe<fn, b>(a: b, fn: fn) {}",
  "export interface I { m<fn>(fn: fn): void; <fn>(fn: fn): void; new <fn>(fn: fn): void }",
  "export type T = { m<fn>(fn: number): void }",
  "export function p<fn>(fn: number, b: 1) { return b; } export function q<fn>(fn: number) {}",
  "export interface I<T> { a<T>(): 1; b(x: T): T }",
  "type T = 1; export interface I { a<T>(x: T): 1; b: T }",
  "export interface I { a<T>(x: T): T; b<T>(x: T): T; c<T>(): 1; d(x: T): 1 }",
  "export interface I { a<T, U extends T>(x: U): 1; b<T>(x: T): 1 }",
], { lang: "ts" });

group("the core rule on TypeScript", 15, [
  "type T = 1; interface I {} enum E { a } let x: typeof y; const y = 1;",
  "import type { A } from 'a'; let b: A; b;",
  "export type M<K> = { [P in K]: 1 }; export function f(a?: number, b = 1) {}",
  "export import A = B.C; import D = B.C;",
  "namespace N { export const a = 1; const b = 1; }",
  "import { I, J } from 'q'; export class A { @I() x: string; constructor(@J.K(1) y: string) { y; } }",
  "export class C { constructor(private a: string, b: string) {} }",
  ["export const g = ({ a, b }) => <p>don't {a} \"{b}\"</p>;", { lang: "tsx" }],
  ["export const g = ({ a, b }) => <p>{b}</p>;", { lang: "tsx" }],
  ["export declare function f(a: number): void; declare const c: number;", { lang: "dts" }],
], { lang: "ts" });

test("the JavaScript API runs the version with suggestions", async () => {
  const [report] = await lintSource("let a;", { noConfigLookup: true, rules: { "no-unused-vars": "error" } });
  expect(report.suggestions.map(s => s.messageId)).toEqual(["removeVar"]);
});
