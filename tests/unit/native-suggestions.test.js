"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { test } = require("node:test");
const { applyFixes, fixSource, lintSource } = require("../../js/api");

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

function rangeOf(text, input = source) {
  const start = input.indexOf(text);
  return [start, start + text.length];
}

const suggestString = {
  messageId: "suggestString",
  fix: { range: rangeOf("undefined"), text: '"undefined"' },
  desc: 'Use `"undefined"` instead of `undefined`.',
};

function checkSuggestions(diagnostics, input = source) {
  assert.deepEqual(diagnostics.map(d => [d.ruleId, d.messageId, d.line]), [
    ["valid-typeof", "invalidValue", 2],
    ["use-isnan", "comparisonWithNaN", 3],
    ["use-isnan", "comparisonWithNaN", 4],
  ]);
  assert.ok(diagnostics.every(d => d.fix === undefined));
  assert.deepEqual(diagnostics[0].suggestions, [{
    ...suggestString,
    fix: { ...suggestString.fix, range: rangeOf("undefined", input) },
  }]);
  assert.deepEqual(diagnostics[1].suggestions, [
    {
      messageId: "replaceWithIsNaN",
      fix: { range: rangeOf(comparison, input), text: '!Number.isNaN("é😀")' },
      desc: "Replace with Number.isNaN.",
    },
    {
      messageId: "replaceWithCastingAndIsNaN",
      fix: { range: rangeOf(comparison, input), text: '!Number.isNaN(Number("é😀"))' },
      desc: "Replace with Number.isNaN and cast to a Number.",
    },
  ]);
  assert.equal(Object.hasOwn(diagnostics[2], "suggestions"), false);
  assert.equal(applyFixes(input, [diagnostics[0].suggestions[0].fix]), input.replace("undefined", '"undefined"'));
  assert.equal(
    applyFixes(input, [diagnostics[1].suggestions[0].fix]),
    input.replace(comparison, '!Number.isNaN("é😀")'),
  );
}

test("lintSource hydrates native suggestions with UTF-16 ranges", async () => {
  const config = { filename: "input.js", rules, noConfigLookup: true };
  checkSuggestions(await lintSource(source, config));
  const bomSource = "\uFEFF" + source;
  checkSuggestions(await lintSource(bomSource, config), bomSource);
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

test("fixSource applies primary fixes and leaves native suggestions available", async () => {
  const input = 'typeof value == "string";\ntypeof value === undefined;';
  const config = { filename: "input.js", rules: { ...rules, eqeqeq: "error" }, noConfigLookup: true };
  const [primary, suggestion] = await lintSource(input, config);
  assert.equal(primary.ruleId, "eqeqeq");
  assert.deepEqual(primary.fix, { range: [13, 15], text: "===" });
  const bomInput = "\uFEFF" + input;
  const [bomPrimary, bomSuggestion] = await lintSource(bomInput, config);
  assert.deepEqual(bomPrimary.fix, { range: [14, 16], text: "===" });
  assert.equal(primary.suggestions, undefined);
  assert.equal(suggestion.fix, undefined);
  assert.equal(suggestion.suggestions[0].messageId, "suggestString");
  assert.deepEqual(await fixSource(input, config), {
    fixed: 'typeof value === "string";\ntypeof value === undefined;',
    remaining: [suggestion],
  });
  assert.deepEqual(await fixSource(bomInput, config), {
    fixed: '\uFEFFtypeof value === "string";\ntypeof value === undefined;',
    remaining: [bomSuggestion],
  });
});

test("Node CLI JSON includes standalone native suggestions for BOM-prefixed source", () => {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "ez-native-suggestions-"));
  try {
    const input = "\uFEFF" + source;
    fs.writeFileSync(path.join(cwd, "input.js"), input);
    fs.writeFileSync(path.join(cwd, "eslint.config.cjs"), `module.exports = { rules: ${JSON.stringify(rules)} };`);
    const cli = path.resolve(__dirname, "../../js/bin/ez.js");
    const node = process.versions.bun ? "node" : process.execPath;
    for (const flags of [[], ["--fix"]]) {
      const result = spawnSync(node, [cli, "lint", "--json", ...flags, "input.js"], { cwd, encoding: "utf8" });
      assert.ifError(result.error);
      assert.equal(result.status, 1, result.stderr);
      const results = JSON.parse(result.stdout);
      assert.equal(results.length, 1);
      checkSuggestions(results[0].diagnostics, input);
      assert.equal(fs.readFileSync(path.join(cwd, "input.js"), "utf8"), input);
    }
  } finally {
    fs.rmSync(cwd, { recursive: true, force: true });
  }
});
