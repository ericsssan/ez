"use strict";
// lintSource parses the file, lints it with the native rules, then runs the JS
// rules on the parsed AST. The native lint used the same shared buffer as that
// AST and overwrote its parent table, so a JS rule walking parents up to the
// root never stopped: with every core rule on, a one-line file hung (#36).
//
// The hang is synchronous, so it runs in a child process with a spawn timeout.
const { test, expect } = require("bun:test");
const { spawnSync } = require("child_process");
const path = require("path");

const API = path.resolve(__dirname, "../../js/api.js");
const INDEX = path.resolve(__dirname, "../../js/index.js");

function lintInChild(rules) {
  const child = `
    const { lintSource } = require(${JSON.stringify(API)});
    lintSource("var m = 1;", ${JSON.stringify({ noConfigLookup: true, rules })})
      .then(d => console.log(JSON.stringify(d.map(x => x.ruleId).sort())));
  `;
  const r = spawnSync(process.execPath, ["-e", child], { encoding: "utf8", timeout: 30_000 });
  // No hang (a timeout kills the child with a signal) and a clean exit;
  // stderr may carry unrelated warnings.
  expect({ status: r.status, signal: r.signal }).toEqual({ status: 0, signal: null });
  return JSON.parse(r.stdout.trim().split("\n").pop());
}

test("a native rule does not clobber the AST the JS rules walk", () => {
  // no-use-before-define runs natively; no-unused-vars runs in JS and calls
  // isInLoop, which walks parents to the root.
  expect(lintInChild({ "no-use-before-define": "error", "no-unused-vars": "error" }))
    .toEqual(["no-unused-vars"]);
}, 40_000);

test("every core rule on a one-line file returns", () => {
  // Omitting rules enables the core defaults. An explicit empty map enables none.
  expect(lintInChild()).toContain("no-unused-vars");
}, 40_000);

test("lintSource reports scratch exhaustion for dense split type arguments", () => {
  const child = `
    const assert = require("node:assert/strict");
    const { lintSource } = require(${JSON.stringify(API)});
    const options = { filename: "scratch.ts", noConfigLookup: true, rules: { "no-debugger": "error" } };
    (async () => {
      await assert.rejects(lintSource("f<A<B<C>>>();".repeat(16000) + "debugger;", options), /native lint.*scratch buffer/);
      assert.deepEqual((await lintSource("f<A<B<C>>>(); debugger;", options)).map(d => d.ruleId), ["no-debugger"]);
    })().catch(err => { console.error(err); process.exitCode = 1; });
  `;
  const r = spawnSync(process.execPath, ["-e", child], { encoding: "utf8", timeout: 30_000 });
  expect({ status: r.status, signal: r.signal, stderr: r.stderr }).toEqual({ status: 0, signal: null, stderr: "" });
}, 40_000);

test("parseSourceLean does not clobber a live AstView from parseSource", () => {
  const ez = require(INDEX);
  const src = "var m = 1;\nfunction f(a) { return a; }\n";
  const ast = ez.parseSource(src);
  const parents = Array.from(ast._parentData);
  const tags = Array.from(ast._nodeTags);
  ez.parseSourceLean("for (const x of y) { if (x) { g(x, [1, 2, 3]); } }\n".repeat(50));
  expect(Array.from(ast._parentData)).toEqual(parents);
  expect(Array.from(ast._nodeTags)).toEqual(tags);
});
