"use strict";
// Dense code (short statements, many nodes per byte) needs 70x-250x its size
// in output buffer, more than the wrappers allocate up front. A parse that
// runs out of room must retry at the size the native side measured instead of
// failing (#39).
//
// The shared output buffer only grows, so each case runs in a fresh child
// process: otherwise an earlier, larger parse leaves room for the later ones
// and they never exercise the retry.
const { test, expect } = require("bun:test");
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const INDEX = path.resolve(__dirname, "../../js/index.js");
const LINE = "function f(a, b) { return a + b * 2 - 1; }\n";

// Node count of `LINE.repeat(reps)` parsed through `api` in a fresh process.
function countIn(api, reps, file) {
  const child = `
    const ez = require(${JSON.stringify(INDEX)});
    const src = ${JSON.stringify(LINE)}.repeat(${reps});
    const file = ${JSON.stringify(file || "")};
    if (file) require("fs").writeFileSync(file, src);
    const r = ${api};
    const ast = r.ast || r;
    console.log(new DataView(ast.buffer).getUint32(8, true));
  `;
  const r = spawnSync(process.execPath, ["-e", child], { encoding: "utf8", timeout: 60_000 });
  expect({ status: r.status, signal: r.signal, stderr: r.stderr }).toEqual({ status: 0, signal: null, stderr: "" });
  return Number(r.stdout.trim().split("\n").pop());
}

// Node counts grow linearly per function; derive them from small parses.
const c10 = countIn("ez.parseSource(src)", 10);
const c20 = countIn("ez.parseSource(src)", 20);
const expected = reps => c10 + (c20 - c10) / 10 * (reps - 10);

for (const reps of [2000, 2500, 6000]) {
  test(`parseSource: ${reps} dense functions (~${Math.round(LINE.length * reps / 1024)} KB)`, () => {
    expect(countIn("ez.parseSource(src)", reps)).toBe(expected(reps));
  }, 60_000);
}

test("parseAndLintSource: dense ~107 KB source", () => {
  expect(countIn("ez.parseAndLintSource(src)", 2500)).toBe(expected(2500));
}, 60_000);

for (const api of ["parse", "parseAndLintNative"]) {
  test(`${api}: dense ~107 KB file`, () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-dense-"));
    try {
      const file = path.join(dir, "dense.js");
      expect(countIn(`ez.${api}(file)`, 2500, file)).toBe(expected(2500));
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);
}

// The densest patterns need well over 128x (fixed retry factors were not
// enough); each must parse through the measured-size retry.
const DENSE = [["x;", 250_000], ["1;", 250_000], ["[];", 200_000], ["a+b;\n", 250_000]];
for (const [pat, reps] of DENSE) {
  test(`parseSource: ${JSON.stringify(pat)} x ${reps}`, () => {
    const child = `
      const ez = require(${JSON.stringify(INDEX)});
      const src = ${JSON.stringify(pat)}.repeat(${reps});
      const small = ez.parseSource(${JSON.stringify(pat)}.repeat(10));
      const per = (new DataView(small.buffer).getUint32(8, true) - 1) / 10;
      const ast = ez.parseSource(src);
      const nodes = new DataView(ast.buffer).getUint32(8, true);
      if (nodes !== 1 + per * ${reps}) throw new Error("node count " + nodes);
      console.log("ok");
    `;
    const r = spawnSync(process.execPath, ["-e", child], { encoding: "utf8", timeout: 60_000 });
    expect({ status: r.status, signal: r.signal, stderr: r.stderr, out: r.stdout.trim() })
      .toEqual({ status: 0, signal: null, stderr: "", out: "ok" });
  }, 60_000);
}
