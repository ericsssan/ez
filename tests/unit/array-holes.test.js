"use strict";
const { test, expect } = require("bun:test");
const path = require("path");

const ez = require(path.resolve(__dirname, "../../js/index.js"));
const { nodeView } = require(path.resolve(__dirname, "../../js/estree-adapter.js"));

test("a comma after a last spread adds no element", () => {
  for (const [code, expected] of [
    ["[...a, ];", ["SpreadElement"]],
    ["[...a, , ];", ["SpreadElement", null]],
  ]) {
    const array = nodeView(ez.parseSource(code), 0).body[0].expression;
    expect(array.elements.map(e => e && e.type)).toEqual(expected);
  }
});
