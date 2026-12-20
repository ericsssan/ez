"use strict";

const assert = require("node:assert/strict");
const { test } = require("node:test");
const { lintSource } = require("../../js/api");
const { parseAndLintSource } = require("../../js/index");

for (const extension of ["jsx", "tsx"]) {
  const config = { filename: `fragment.${extension}`, noConfigLookup: true };

  test(`public indent handles a split closing fragment in ${extension}`, async () => {
    const options = { ...config, rules: { indent: ["error", 4] } };
    const source = "<>\n    <A />\n<\n/>\n";
    assert.deepEqual(await lintSource(source, options), []);
    assert.deepEqual(await lintSource(source.replace("    ", "  "), {
      ...options,
      filename: `misindented.${extension}`,
    }), [{
      ruleId: "indent",
      message: "Expected indentation of 4 spaces but found 2.",
      severity: 2,
      messageId: "wrongIndentation",
      line: 2,
      column: 1,
      endLine: 2,
      endColumn: 3,
      fix: { range: [3, 5], text: "    " },
    }]);
  });

  test(`closing fragment and token ranges in ${extension} use BOM-stripped UTF-16`, async () => {
    const source = "const x = <>é😀 /\r\n< /* é😀 / > */\r\n / >;\r\n";
    const textStart = source.indexOf("é");
    const start = source.indexOf("< /*");
    const slash = source.indexOf("/ >;");
    const end = source.indexOf(";");
    const expectedTokens = [
      ["JSXText", "é😀 /\r\n", [textStart, start]],
      ["Punctuator", "<", [start, start + 1]],
      ["Punctuator", "/", [slash, slash + 1]],
      ["Punctuator", ">", [end - 1, end]],
      ["Punctuator", ";", [end, end + 1]],
    ];
    const summarize = ({ type, value, range }) => [type, value, range];
    let actual;
    const probe = {
      create({ sourceCode }) {
        return {
          JSXClosingFragment(node) {
            actual = {
              hasBOM: sourceCode.hasBOM,
              range: node.range,
              loc: node.loc,
              tokens: sourceCode.ast.tokens.slice(-5).map(summarize),
              first: summarize(sourceCode.getFirstToken(node)),
              last: summarize(sourceCode.getLastToken(node)),
            };
          },
        };
      },
    };
    const diagnostics = await lintSource("\uFEFF" + source, {
      ...config,
      rules: { "test/probe": "error" },
      plugins: [{ prefix: "test", plugin: { rules: { probe } } }],
    });
    assert.deepEqual(diagnostics, []);
    assert.deepEqual(actual, {
      hasBOM: true,
      range: [start, end],
      loc: { start: { line: 2, column: 0 }, end: { line: 3, column: 4 } },
      tokens: expectedTokens,
      first: expectedTokens[1],
      last: expectedTokens[3],
    });
  });
}

test("combined TSX parse and lint preserves byte diagnostics and UTF-16 spans", () => {
  const source = '\uFEFF// é😀\r\ntypeof value == "string";\r\n<>\r\n    <A />\r\n<\r\n/>\r\n';
  const { ast, diags } = parseAndLintSource(source, {
    filename: "combined.tsx",
    rules: { eqeqeq: "error" },
  });
  assert.equal(ast.parseError, null);
  assert.equal(diags.length, 1);
  const [diagnostic] = diags;
  assert.equal(diagnostic.ruleName, "eqeqeq");
  const operator = source.indexOf("==");
  const byteOffset = Buffer.byteLength(source.slice(1, operator));
  assert.deepEqual([diagnostic.offset, diagnostic.endOffset], [byteOffset, byteOffset + 2]);
  assert.deepEqual(diagnostic.fix, { range: [operator, operator + 2], text: "===" });

  const closingAngle = source.lastIndexOf(">");
  const lastToken = ast.tokenCount - 2; // The final token is EOF.
  assert.equal(ast.tokenStart(lastToken), closingAngle - 1);
  assert.equal(ast._rawTokenText(lastToken), ">");
});
