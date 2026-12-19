"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { test } = require("node:test");
const { fixSource, lintSource } = require("../../js/api");

const rules = { "valid-typeof": "error", "use-isnan": "error" };
const comparison = '"é😀" != NaN';
const source = [
  "// é😀\r",
  "typeof value === undefined;",
  comparison + ";",
  "value < NaN;",
  "// ez-disable-next-line use-isnan",
  "value == NaN;",
].join("\n");

function rangeOf(text) {
  const start = source.indexOf(text);
  return [start, start + text.length];
}

const suggestString = {
  messageId: "suggestString",
  fix: { range: rangeOf("undefined"), text: '"undefined"' },
  desc: 'Use `"undefined"` instead of `undefined`.',
};

function checkSuggestions(diagnostics) {
  assert.deepEqual(diagnostics.map(d => [d.ruleId, d.messageId, d.line]), [
    ["valid-typeof", "invalidValue", 2],
    ["use-isnan", "comparisonWithNaN", 3],
    ["use-isnan", "comparisonWithNaN", 4],
  ]);
  assert.ok(diagnostics.every(d => d.fix === undefined));
  assert.deepEqual(diagnostics[0].suggestions, [suggestString]);
  assert.deepEqual(diagnostics[1].suggestions, [
    {
      messageId: "replaceWithIsNaN",
      fix: { range: rangeOf(comparison), text: '!Number.isNaN("é😀")' },
      desc: "Replace with Number.isNaN.",
    },
    {
      messageId: "replaceWithCastingAndIsNaN",
      fix: { range: rangeOf(comparison), text: '!Number.isNaN(Number("é😀"))' },
      desc: "Replace with Number.isNaN and cast to a Number.",
    },
  ]);
  assert.equal(Object.hasOwn(diagnostics[2], "suggestions"), false);
}

test("lintSource hydrates native suggestions with UTF-16 ranges", async () => {
  const config = { filename: "input.js", rules, noConfigLookup: true };
  checkSuggestions(await lintSource(source, config));
  const { fixed, remaining } = await fixSource(source, config);
  assert.equal(fixed, source);
  checkSuggestions(remaining);

  const [strict] = await lintSource("typeof value === undefined;", {
    ...config,
    rules: { "valid-typeof": ["error", { requireStringLiterals: true }] },
  });
  assert.equal(strict.messageId, "notString");
  assert.deepEqual(strict.suggestions, [{
    ...suggestString,
    fix: { range: [17, 26], text: '"undefined"' },
  }]);
});

test("Node CLI JSON includes standalone native suggestions", () => {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "ez-native-suggestions-"));
  try {
    fs.writeFileSync(path.join(cwd, "input.js"), source);
    fs.writeFileSync(path.join(cwd, "eslint.config.cjs"), `module.exports = { rules: ${JSON.stringify(rules)} };`);
    const cli = path.resolve(__dirname, "../../js/bin/ez.js");
    const node = process.versions.bun ? "node" : process.execPath;
    const result = spawnSync(node, [cli, "lint", "--json", "input.js"], { cwd, encoding: "utf8" });
    assert.ifError(result.error);
    assert.equal(result.status, 1, result.stderr);
    const results = JSON.parse(result.stdout);
    assert.equal(results.length, 1);
    checkSuggestions(results[0].diagnostics);
  } finally {
    fs.rmSync(cwd, { recursive: true, force: true });
  }
});
