"use strict";

const { test, expect } = require("bun:test");
const fs = require("node:fs");
const { createRequire } = require("node:module");
const os = require("node:os");
const path = require("node:path");
const { lint, lintSource } = require("../../js/api");
const { builtinRules } = createRequire(require.resolve("../../js/api"))("eslint/use-at-your-own-risk");

const codePathRules = [
  "array-callback-return", "complexity", "consistent-return", "constructor-super",
  "getter-return", "no-constructor-return", "no-fallthrough", "no-invalid-this",
  "no-promise-executor-return", "no-this-before-super", "no-unreachable-loop",
  "no-unreachable", "no-useless-assignment", "no-useless-return", "require-atomic-updates",
];

async function checkFileOrders(fixtures, ruleNames, verify, plugins) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-code-paths-"));
  const config = () => ({
    includeClean: true,
    rules: Object.fromEntries(ruleNames.map(rule => [rule, "error"])),
    plugins,
  });
  try {
    for (const reversed of [false, true]) {
      // lint() sorts paths, so reverse the filename prefixes to reverse traversal.
      const files = fixtures.map(([name, text], i) => {
        const file = path.join(dir, `${reversed ? fixtures.length - 1 - i : i}-${name}`);
        fs.writeFileSync(file, text);
        return { file, text };
      });
      const expected = [];
      for (const { file } of files) {
        expected.push((await lint([file], config()))[0]);
      }
      verify(expected.map(result => result.diagnostics));
      const byFile = (a, b) => a.file < b.file ? -1 : a.file > b.file ? 1 : 0;
      const ordered = files.slice().sort(byFile);
      expect(await lint(ordered.map(f => f.file), config())).toEqual(expected.slice().sort(byFile));

      const sourceConfig = config();
      for (const { file, text } of ordered) {
        sourceConfig.filename = file;
        expect(await lintSource(text, sourceConfig)).toEqual(expected.find(f => f.file === file).diagnostics);
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
}

function checkCodePathRules(prefix, plugins) {
  return checkFileOrders([
    ["a.js", "foo();\n"],
    ["b.js", "foo();\nbar();\n"],
    ["empty.js", ""],
    ["malformed.js", "const = ;"],
    ["common.cjs", "module.exports = function f() { return 1; foo(); };"],
    ["module.mjs", "export function f(x) { if (x) return 1; }"],
  ], codePathRules.map(rule => prefix + rule), ([a, b, empty, malformed, common, module]) => {
    expect(a).toEqual([]);
    expect(b).toEqual([]);
    expect(empty).toEqual([]);
    expect(malformed).toHaveLength(1);
    expect(malformed[0].fatal).toBe(true);
    expect(common.map(d => d.ruleId)).toContain(prefix + "no-unreachable");
    expect(module.map(d => d.ruleId)).toContain(prefix + "consistent-return");
  }, plugins);
}

test("code-path rules agree between batch, single-file and source linting", async () => {
  await checkCodePathRules("");
});

test("the JavaScript versions of all bundled code-path rules agree too", async () => {
  // An alias routes rules with native implementations through the JS runner too.
  const rules = Object.fromEntries(codePathRules.map(rule => [rule, builtinRules.get(rule)]));
  await checkCodePathRules("core/", [{ prefix: "core", plugin: { rules } }]);
});

test("a throwing code-path rule leaves later files unaffected", async () => {
  await checkFileOrders([
    ["a.tsx", fs.readFileSync(path.join(__dirname, "../../bench/fixtures/app-render.tsx"), "utf8")],
    ["b.js", "function f(a) { let x = 1; x = 2; return a; }\n"],
  ], ["no-useless-assignment", "consistent-return", "no-useless-return"], ([throwing, clean]) => {
    expect(throwing.filter(d => d.message.startsWith("Plugin error:")).map(d => d.ruleId))
      .toEqual(["no-useless-assignment"]);
    expect(clean).toEqual([]);
  });
});
