"use strict";
const { test, expect } = require("bun:test");
const path = require("path");
const ez = require(path.join(__dirname, "../../js/index.js"));

const config = ez.buildNativeConfig({ rules: { "no-debugger": "error" } });
const positions = source => ez.lintSourceNative(source, { filename: "a.js", config })
  .map(d => [d.line, d.col, d.endCol]);

test("columns count UTF-16 code units and skip a byte order mark", () => {
  expect(positions('\uFEFF"é€😀"; debugger;\r\n\t"😀"; debugger;\u2028"é"; debugger;\n'))
    .toEqual([[1, 8, 17], [2, 7, 16], [3, 5, 14]]);
});

test("columns far into a long line", () => {
  const unit = '"é€😀"; debugger;';
  expect(positions(unit.repeat(500))).toEqual(
    Array.from({ length: 500 }, (_, i) => [1, i * unit.length + 8, i * unit.length + 17]));
});
