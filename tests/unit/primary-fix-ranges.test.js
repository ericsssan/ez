"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { test } = require("node:test");
const { fix, fixSource, lint, lintSource } = require("../../js/api");

const rules = { eqeqeq: "error", "valid-typeof": "error" };
const config = { filename: "input.js", rules, noConfigLookup: true };
const body = 'typeof value == "string";\r\ntypeof value === undefined;\r\n';
const corrected = 'typeof value === "string";\r\ntypeof value === undefined;\r\n';
const bom = "\uFEFF";
const prefix = bom + "// é😀\r\n";
const source = prefix + body;
const expected = prefix + corrected;

function checkPrimary(diagnostics, input) {
  const start = input.indexOf("==");
  assert.equal(diagnostics[0].ruleId, "eqeqeq");
  assert.deepEqual(diagnostics[0].fix, { range: [start, start + 2], text: "===" });
}

function checkRemaining(diagnostics) {
  assert.deepEqual(diagnostics.map(d => [d.ruleId, d.fix]), [["valid-typeof", undefined]]);
}

test("fixSource applies primary edits in original UTF-16 coordinates", async () => {
  for (const leadingText of [bom, prefix, "// é😀\r\n"]) {
    const input = leadingText + body;
    checkPrimary(await lintSource(input, config), input);
    const { fixed, remaining } = await fixSource(input, config);
    assert.equal(fixed, leadingText + corrected);
    checkRemaining(remaining);
  }
});

test("native and plugin primary edits can be applied together on BOM input", async () => {
  const rename = {
    meta: { fixable: "code" },
    create(context) {
      return {
        Identifier(node) {
          if (node.name === "value") {
            context.report({ node, message: "Rename value", fix: fixer => fixer.replaceText(node, "other") });
          }
        },
      };
    },
  };
  const { fixed, remaining } = await fixSource(source, {
    ...config,
    rules: { ...rules, "test/rename": "error" },
    plugins: [{ prefix: "test", plugin: { rules: { rename } } }],
  });
  assert.equal(fixed, prefix + 'typeof other === "string";\r\ntypeof other === undefined;\r\n');
  checkRemaining(remaining);
});

test("file API and Node CLI preserve the BOM and CRLF when applying primary fixes", async () => {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "ez-primary-fix-"));
  try {
    const input = path.join(cwd, "input.js");
    fs.writeFileSync(input, source);
    const [linted] = await lint([input], config);
    checkPrimary(linted.diagnostics, source);
    const { results, fixedFiles } = await fix([input], config);
    assert.deepEqual(fixedFiles, [input]);
    assert.equal(results.length, 1);
    checkRemaining(results[0].diagnostics);
    assert.equal(fs.readFileSync(input, "utf8"), expected);

    fs.writeFileSync(path.join(cwd, "eslint.config.cjs"), `module.exports = { rules: ${JSON.stringify(rules)} };`);
    const cli = path.resolve(__dirname, "../../js/bin/ez.js");
    const node = process.versions.bun ? "node" : process.execPath;
    for (const [command, apply] of [["lint", false], ["lint", true], ["check", true]]) {
      fs.writeFileSync(input, source);
      const flags = apply ? ["--fix"] : [];
      const result = spawnSync(node, [cli, command, "--json", ...flags, "input.js"], { cwd, encoding: "utf8" });
      assert.ifError(result.error);
      assert.equal(result.status, 1, result.stderr);
      const entries = JSON.parse(result.stdout);
      assert.equal(entries.length, 1);
      if (apply) checkRemaining(entries[0].diagnostics);
      else checkPrimary(entries[0].diagnostics, source);
      assert.equal(fs.readFileSync(input, "utf8"), apply ? expected : source);
    }
  } finally {
    fs.rmSync(cwd, { recursive: true, force: true });
  }
});
