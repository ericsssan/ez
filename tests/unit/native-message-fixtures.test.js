"use strict";

const assert = require("node:assert/strict");
const { readFileSync } = require("node:fs");
const { join } = require("node:path");
const { test } = require("bun:test");
const { lintSource } = require("../../js/api");
const { getNativeRules, lintSourceNative, sourceTypeForFile } = require("../../js/index");
const { getNativeMessageTemplate } = require("../../js/load-plugin");

function checkHydration(native, hydrated, filename) {
  const location = `${filename}:${native.line}:${native.col + 1} ${native.ruleName}/${native.messageId}`;
  assert.equal(hydrated.ruleId, native.ruleName, location);
  assert.equal(hydrated.messageId, native.messageId, location);
  assert.equal(hydrated.line, native.line, location);
  assert.equal(hydrated.column, native.col + 1, location);
  assert.deepEqual(hydrated.fix, native.fix, location);

  const template = getNativeMessageTemplate(native.ruleName, native.messageId);
  if (template == null) return false;
  // Inspect placeholders in the original template so an interpolated value
  // can contain literal braces, including text identical to a placeholder.
  let interpolated = false;
  const expected = template.replace(/\{\{\s*(\w+)\s*\}\}/g, (token, key) => {
    interpolated = true;
    assert.ok(Object.hasOwn(native.data ?? {}, key), `${location} missing data for ${token}`);
    return native.data[key];
  });
  assert.equal(hydrated.message, expected, location);
  return interpolated;
}

// Fixed JS and TSX samples keep this test bounded. It enables the entire
// binding registry, but exercises only reports reached with default options
// in these files. The public API currently hydrates core templates, so
// diagnostics using fallback labels and suggestion messages are outside the
// placeholder check. This is a regression test, not the full audit in #19.
for (const fixture of ["react-dom.js", "app-render.tsx"]) {
  test(`registered native rules hydrate messages on ${fixture}`, async () => {
    const names = [...getNativeRules().keys()];
    assert.ok(names.length > 0, "native rule registry is empty");
    const rules = Object.fromEntries(names.map(name => [name, "error"]));
    // Supply descriptors for native rules that have no core JS descriptor,
    // so config resolution can dispatch every registered rule to the binding.
    const corePlugins = names.map(name => ({ meta: { name } }));
    const filename = join(__dirname, "../../bench/fixtures", fixture);
    const source = readFileSync(filename, "utf8");
    const hydrated = await lintSource(source, { filename, rules, corePlugins, noConfigLookup: true });
    const fatal = hydrated.find(d => d.fatal);
    assert.ok(!fatal, fatal?.message);
    const native = lintSourceNative(source, { filename, rules, sourceType: sourceTypeForFile(filename) })
      .sort((a, b) => a.line - b.line || a.col - b.col);
    assert.equal(hydrated.length, native.length);
    let templated = 0;
    for (const [i, diagnostic] of native.entries()) {
      if (checkHydration(diagnostic, hydrated[i], fixture)) templated++;
    }
    assert.ok(templated > 0, `no interpolated native diagnostics on ${fixture}`);
  });
}

test("hydration preserves placeholder-shaped text in native message data", async () => {
  const source = 'const value = { "{{prevName}}": 1, z: 2 };';
  const rules = { "sort-keys": "error" };
  const native = lintSourceNative(source, { rules });
  const hydrated = await lintSource(source, { rules, noConfigLookup: true });
  assert.equal(native.length, 1);
  assert.equal(hydrated.length, 1);
  assert.ok(checkHydration(native[0], hydrated[0], "<input>"));
  assert.equal(hydrated[0].message, "Expected object keys to be in ascending order. 'z' should be before '{{prevName}}'.");
});
