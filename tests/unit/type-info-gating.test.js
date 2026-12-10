"use strict";
// Who gets the native type facade (`parserServices.program`)?
//
//  * CLI / LSP (api.js passes no languageOptions → `_typeInfoRequested`
//    undefined): only rules in `_TYPE_FACADE_RULES`; every other rule sees a
//    null program and skips instead of hitting unimplemented facade surface.
//  * Callers that pass languageOptions (the differential harness): every rule
//    sees the facade iff the case's parserOptions requested type info.
const { test, expect } = require("bun:test");
const path = require("path");
const api = require("../../js/api");
const { parseSource, getTagNames } = require("../../js/index");
const { runPlugins, _TYPE_FACADE_RULES } = require("../../js/eslint-runner");

const tsPlugin = require(require.resolve("@typescript-eslint/eslint-plugin", {
  paths: [path.resolve(__dirname, "../../js")],
}));

const SRC = "declare const x: any; export const y = x.foo; export function f(a: any) { return a.b.c; }";

async function countFor(rule) {
  const full = `@typescript-eslint/${rule}`;
  const diags = await api.lintSource(SRC, {
    filename: "t.ts",
    plugins: [{ prefix: "@typescript-eslint", plugin: tsPlugin }],
    rules: { [full]: "error" },
  });
  return diags.filter(d => d.ruleId === full).length;
}

test("lintSource (CLI/LSP path) keeps allowlisted type-aware rules", async () => {
  expect(await countFor("no-unsafe-member-access")).toBe(2);
  expect(await countFor("no-unsafe-return")).toBe(1);
  expect(await countFor("no-unsafe-assignment")).toBe(1);
});

// A rule that records whether it saw a program in create() and in a visitor.
function probeRule(name, seen) {
  return {
    meta: { name, schema: [] },
    create(context) {
      seen.create = context.sourceCode.parserServices?.program != null;
      return {
        Program() { seen.visitor = context.sourceCode.parserServices?.program != null; },
      };
    },
  };
}

function runProbe(name, extraOptions) {
  const seen = {};
  const ast = parseSource(SRC, { filename: "t.ts" });
  runPlugins(ast, [probeRule(name, seen)], {
    tagNames: getTagNames(), filename: "t.ts", ruleConfig: {}, ...extraOptions,
  });
  return seen;
}

test("CLI/LSP path: non-allowlisted rules see no program", () => {
  expect(_TYPE_FACADE_RULES.has("probe/not-allowlisted")).toBe(false);
  expect(runProbe("probe/not-allowlisted", {})).toEqual({ create: false, visitor: false });
});

test("CLI/LSP path: allowlisted rules see the program in create() and visitors", () => {
  const id = "probe/allowlisted";
  _TYPE_FACADE_RULES.add(id);
  try {
    expect(runProbe(id, {})).toEqual({ create: true, visitor: true });
  } finally {
    _TYPE_FACADE_RULES.delete(id);
  }
});

test("explicit languageOptions gate on parserOptions, not the allowlist", () => {
  const typed = { languageOptions: { parserOptions: { projectService: true } } };
  expect(runProbe("probe/not-allowlisted", typed)).toEqual({ create: true, visitor: true });
  const untyped = { languageOptions: {} };
  expect(runProbe("probe/not-allowlisted", untyped)).toEqual({ create: false, visitor: false });
  const id = "probe/allowlisted";
  _TYPE_FACADE_RULES.add(id);
  try {
    expect(runProbe(id, untyped)).toEqual({ create: false, visitor: false });
  } finally {
    _TYPE_FACADE_RULES.delete(id);
  }
});
