"use strict";
// A type alias and an import (or two imports) with the same name merge into
// one Variable with several defs, as in typescript-eslint's scope manager.
// The merged Variable must keep the references of every merged symbol: Zig
// attaches a value read to the import's symbol, not to the lowest-id one.
const { test, expect } = require("bun:test");
const api = require("../../js/api");

async function probe(src) {
  const seen = { declared: [], scope: [] };
  const rule = {
    meta: { schema: [] },
    create(ctx) {
      const summary = (v) => ({ defs: v.defs.map(d => d.type), refs: v.references.length });
      return {
        ImportDeclaration(node) {
          for (const v of ctx.sourceCode.getDeclaredVariables(node)) {
            if (v.name === "X") seen.declared.push(summary(v));
          }
        },
        "Program:exit"() {
          for (const s of ctx.sourceCode.scopeManager.scopes) {
            for (const v of s.variables) if (v.name === "X") seen.scope.push(summary(v));
          }
        },
      };
    },
  };
  await api.lintSource(src, {
    filename: "t.ts",
    plugins: [{ prefix: "p", plugin: { rules: { probe: rule } } }],
    rules: { "p/probe": "error" },
  });
  return seen;
}

// Expected values are typescript-eslint's scope manager output for each source.
test("type alias declared before the import keeps the value reference", async () => {
  const seen = await probe("type X = 1; import X from 'a'; console.log(X);");
  expect(seen.declared).toEqual([{ defs: ["Type", "ImportBinding"], refs: 1 }]);
  expect(seen.scope).toEqual([{ defs: ["Type", "ImportBinding"], refs: 1 }]);
});

test("import declared before the type alias keeps the value reference", async () => {
  const seen = await probe("import X from 'a'; type X = 1; console.log(X);");
  expect(seen.declared).toEqual([{ defs: ["ImportBinding", "Type"], refs: 1 }]);
  expect(seen.scope).toEqual([{ defs: ["ImportBinding", "Type"], refs: 1 }]);
});

test("type and value references both land on the merged variable", async () => {
  const seen = await probe("type X = 1; import X from 'a'; let y: X; console.log(X);");
  expect(seen.declared).toEqual([{ defs: ["Type", "ImportBinding"], refs: 2 }]);
  expect(seen.scope).toEqual([{ defs: ["Type", "ImportBinding"], refs: 2 }]);
});

test("duplicate imports keep the reference", async () => {
  const seen = await probe("import X from 'a'; import X from 'b'; console.log(X);");
  expect(seen.scope).toEqual([{ defs: ["ImportBinding", "ImportBinding"], refs: 1 }]);
  for (const d of seen.declared) expect(d).toEqual({ defs: ["ImportBinding", "ImportBinding"], refs: 1 });
});
