const { test, expect } = require("bun:test");
const { createRequire } = require("node:module");
const { buildNativeConfig, lintSourceNative, parseSource } = require("../../js/index.js");

const req = createRequire(require.resolve("../../js/index.js"));
const { Linter } = req("eslint");
const parser = req("@typescript-eslint/parser");

test.each([
  ["computed superclass", "function f(A: any, B: string) { return class extends A[B] {}; }", []],
  ["undefined computed key", "function f(A: any) { return class extends A[MissingKey] {}; }", ["MissingKey"]],
  ["undefined superclass object", "function f(B: string) { return class extends MissingBase[B] {}; }", ["MissingBase"]],
  ["body alias sharing a parameter name", "function f(a: number, b: a): a { type a = string; return b }", []],
  ["escaped alias and destructured parameter", String.raw`function f({ a }: { a: number }, b: a) { type \u0061 = string; return b }`, []],
  ["binding-pattern annotation", "function f(a: number, { b }: a) { type a = { b: string }; return b }", []],
  ["type literal in direct annotations", "function f(a: number, b: { key: a }): { key: a } { type a = string; return b }", []],
  ["arrow body alias", "const f = (a: number, b: a) => { type a = string; return b };", []],
  ["method body alias", "const o = { f(a: number, b: a) { type a = string; return b } };", []],
  ["parameter decorator type assertion", "function dec(x: unknown) { return () => {} } class C { constructor(@dec(null as a) a: number, b: a) { type a = string; } }", ["a"]],
  ["parameter without a matching alias", "function f(a: number, b: a) { return b }", ["a"]],
  ["body alias without a matching parameter", "function f(b: a) { type a = string; return b }", ["a"]],
  ["alias in a nested block", "function f(a: number, b: a) { { type a = string } return b }", ["a"]],
  ["undefined value in a parameter default", "function f(a: number, b: a = missing) { type a = string; return b }", ["missing"]],
  ["infer sharing a parameter name", "function f(R: number): string extends infer R ? R : never { throw R }", []],
  ["infer outside the true branch", "function f(R: number): string extends infer R ? R : R { throw R }", ["R"]],
  ["parameter named like another function type's type parameter", "export type F = <T>(x: T) => void; export const g = (T: T) => 1;", ["T"]],
  ["parameter named like a constructor type's type parameter", "type F = new <T>(T: T) => T; export const g = (T: T) => T;", ["T"]],
  ["parameter named like another method's type parameter", "class C { m<T>(T: T): T { return T } } export const g = (T: T) => T;", ["T"]],
  ["function nested in a generic method", "class C { m<T>() { return function (T: T) { return T } } }", []],
])("native no-undef matches TypeScript-aware ESLint for %s", (_name, source, expected) => {
  const filename = "fixture.ts";
  const sourceType = "module";
  const rules = { "no-undef": "error" };
  const parserOptions = { experimentalDecorators: true };
  expect(parseSource(source, { filename, sourceType, parserOptions }).parseError).toBeNull();

  const eslint = new Linter().verify(source, [{
    files: ["**/*.ts"],
    languageOptions: { parser, sourceType, parserOptions },
    rules,
  }], { filename });
  expect(eslint.every(d => d.ruleId === "no-undef")).toBe(true);
  expect(eslint.map(d => source.slice(d.column - 1, d.endColumn - 1))).toEqual(expected);

  const native = lintSourceNative(source, { filename, sourceType, parserOptions, rules });
  expect(native.map(d => [d.ruleName, d.line, d.col + 1, d.endCol + 1, d.data.name])).toEqual(
    eslint.map(d => [d.ruleId, d.line, d.column, d.endColumn, source.slice(d.column - 1, d.endColumn - 1)]),
  );
});

// es-parser leaves some of these type positions without a parent node.
test.each([
  ["object pattern annotation", "const { a }: T = T as any;"],
  ["array pattern annotation", "const [q]: T[] = T as any;"],
  ["nested pattern annotation", "const { a: { b } }: T = T as any;"],
  ["pattern with a default", "let { a = 1 }: T = T as any;"],
  ["import type arguments", 'let a: import("./x").Y<T>;'],
  ["typeof import type arguments", 'let a: typeof import("x").Y<T>;'],
  ["class expression implements", "return class implements I<T> {};"],
  ["class implements", "class D implements I<T> {}"],
  ["class decorator", "let dec: any; @dec<T>() class D {}"],
  ["member decorator", "let dec: any; class D { @dec<T>() m() {} }"],
  ["object getter return type", "return { get x(): T { return T } };"],
  ["JSX type arguments", "return <Foo<T> />;", "fixture.tsx"],
])("native no-undef keeps a method's type parameter in %s", (_name, body, filename = "fixture.ts") => {
  const source = `class C { m<T>(T: T) { ${body} } }`;
  const rules = { "no-undef": "error" };
  const sourceType = "module";
  expect(parseSource(source, { filename, sourceType }).parseError).toBeNull();

  const eslint = new Linter().verify(source, [{
    files: ["**/*.ts", "**/*.tsx"],
    languageOptions: { parser, sourceType },
    rules,
  }], { filename });
  const native = lintSourceNative(source, { filename, sourceType, rules });
  expect(native.map(d => [d.ruleName, d.col + 1])).toEqual(eslint.map(d => [d.ruleId, d.column]));
});

const libraryTypesAndValues = [
  "type Async = AsyncIterator<number>;",
  "type Weak = WeakRef<object>;",
  "type Unknown = MissingType;",
  "AsyncIterator;",
  "WeakRef;",
  "type Constructor = typeof WeakRef;",
].join("\n");

test.each([
  [2019, [["no-undef", 5, 1], ["no-undef", 6, 27]]],
  [2021, []],
])("no-undef recognizes TypeScript library types with ecmaVersion %s", (ecmaVersion, valueReports) => {
  const filename = "fixture.ts";
  const rules = { "no-undef": "error" };
  const eslint = new Linter().verify(libraryTypesAndValues, [{
    files: ["**/*.ts"],
    languageOptions: { parser, ecmaVersion },
    rules,
  }], { filename });
  const eslintReports = eslint.map(d => [d.ruleId, d.line, d.column]);
  expect(eslintReports).toEqual([
    ["no-undef", 3, 16],
    ["no-undef", 4, 1],
  ]);

  const config = buildNativeConfig({ rules, languageOptions: { ecmaVersion } });
  const native = lintSourceNative(libraryTypesAndValues, { filename, config });
  // The reference parser's default TS library also supplies the WeakRef
  // runtime value. Ez continues to check value uses against ecmaVersion.
  expect(native.map(d => [d.ruleName, d.line, d.col + 1])).toEqual([...eslintReports, ...valueReports]);
});

test("no-undef honors an explicitly disabled TypeScript library global", () => {
  const config = buildNativeConfig({
    languageOptions: { globals: { WeakRef: "off" } },
    rules: { "no-undef": "error" },
  });
  const diags = lintSourceNative("type Weak = WeakRef<object>;\nWeakRef;", {
    filename: "fixture.ts",
    config,
  });
  expect(diags.map(d => [d.ruleName, d.line])).toEqual([["no-undef", 1], ["no-undef", 2]]);
});
