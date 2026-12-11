"use strict";
// A parse buffer that runs out partway through the multi-threaded NAPI parse
// (sources of 100 KB and up start a semantic worker and a traversal thread)
// must fail that file cleanly: parse returns 0, the process stays up, and the
// next parse in the same process is correct.
//
// The sweep runs in a child process so a crash shows up as a failed test
// with its signal, not as a dead test runner.
const { test, expect } = require("bun:test");
const { spawnSync } = require("child_process");
const path = require("path");

const CHILD = `
const b = require(${JSON.stringify(path.resolve(__dirname, "../../zig-out/lib/ez.node"))});
const HEADER = 136;
// ~107 KB: over the 100 KB streaming threshold, dense enough that the AST
// needs far more than the 32x buffer the JS wrappers allocate.
const src = Buffer.from("function f(a, b) { return a + b * 2 - 1; }\\n".repeat(2500));

function parseWith(mult) {
  const size = HEADER + src.length * mult;
  const buf = new ArrayBuffer(size);
  const start = size - src.length;
  new Uint8Array(buf).set(src, start);
  const used = b.parse(buf, start, src.length, 0);
  return { used, nodes: used ? new DataView(buf).getUint32(8, true) : 0 };
}

const ref = parseWith(128);
if (!ref.used || !ref.nodes) throw new Error("reference parse failed");
let failed = 0, ok = 0;
// Every buffer size from far too small to ample: running out of room lands
// at a different allocation (parse, parents, traversal, UTF-16 arrays,
// semantic data) each time.
for (let mult = 8; mult <= 96; mult++) {
  const r = parseWith(mult);
  if (r.used === 0) { failed++; continue; }
  ok++;
  if (r.nodes !== ref.nodes) throw new Error("x" + mult + ": node count " + r.nodes + " != " + ref.nodes);
}
const again = parseWith(128);
if (again.nodes !== ref.nodes) throw new Error("parse after failures: node count " + again.nodes + " != " + ref.nodes);
console.log(JSON.stringify({ failed, ok }));
`;

test("parse fails cleanly when the buffer runs out mid-parse", () => {
  const r = spawnSync(process.execPath, ["-e", CHILD], { encoding: "utf8", timeout: 120_000 });
  expect({ signal: r.signal, status: r.status, stderr: r.stderr }).toEqual({ signal: null, status: 0, stderr: "" });
  const { failed, ok } = JSON.parse(r.stdout.trim().split("\n").pop());
  // The sweep must cover both outcomes, or it no longer exercises the
  // out-of-room paths.
  expect(failed).toBeGreaterThan(0);
  expect(ok).toBeGreaterThan(0);
}, 120_000);
