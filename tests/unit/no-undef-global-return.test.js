const { test, expect } = require("bun:test");
const { createRequire } = require("node:module");
const { lintSourceNative } = require("../../js/index.js");

const req = createRequire(require.resolve("../../js/index.js"));
const { Linter } = req("eslint");
const source = String.raw`function ordinary() { return 1; }
arguments;
(() => () => arguments)();
\u0061rguments;
missing;`;
const rules = { "no-undef": "error" };

test.each([
  ["script", true, [[5, 1]]],
  ["script", false, [[2, 1], [3, 14], [4, 1], [5, 1]]],
  ["commonjs", false, [[5, 1]]],
  ["module", true, [[2, 1], [3, 14], [4, 1], [5, 1]]],
])("native no-undef matches ESLint for %s with globalReturn %o", (sourceType, globalReturn, expected) => {
  const filename = "fixture.js";
  const parserOptions = { ecmaFeatures: { globalReturn } };
  const eslint = new Linter().verify(source, [{ languageOptions: { sourceType, parserOptions }, rules }], { filename });
  const reports = eslint.map(d => [d.ruleId, d.line, d.column]);
  expect(reports).toEqual(expected.map(([line, column]) => ["no-undef", line, column]));

  const native = lintSourceNative(source, { filename, sourceType, parserOptions, rules });
  expect(native.map(d => [d.ruleName, d.line, d.col + 1])).toEqual(reports);
});
