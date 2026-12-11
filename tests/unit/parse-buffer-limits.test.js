"use strict";
// Output-buffer limits (#39 follow-up): maxBufferBytes caps every allocation
// and fails with a clear "source too large" error; a failure that is not for
// lack of room is not retried; the parse-into-buffer APIs report the size
// they need; and a shared buffer grown for one large parse is not kept.
//
// Each case runs in a fresh child process: the shared buffer is per process.
const { test, expect } = require("bun:test");
const { spawnSync } = require("child_process");
const fs = require("fs");
const os = require("os");
const path = require("path");

const INDEX = path.resolve(__dirname, "../../js/index.js");
const NATIVE = path.resolve(__dirname, "../../zig-out/lib/ez.node");

function run(body) {
  const child = `
    const ez = require(${JSON.stringify(INDEX)});
    const b = require(${JSON.stringify(NATIVE)});
    const out = (() => { ${body} })();
    console.log(JSON.stringify(out));
  `;
  const r = spawnSync(process.execPath, ["-e", child], { encoding: "utf8", timeout: 60_000 });
  expect({ status: r.status, signal: r.signal, stderr: r.stderr }).toEqual({ status: 0, signal: null, stderr: "" });
  return JSON.parse(r.stdout.trim().split("\n").pop());
}

const DENSE = '"a+b;\\n".repeat(100_000)'; // 500 KB, needs ~100 MB

test("maxBufferBytes: a parse over the limit fails with 'source too large'", () => {
  const out = run(`
    const errs = [];
    const src = ${DENSE};
    for (const f of [() => ez.parseSource(src, { maxBufferBytes: 32 << 20 }),
                     () => ez.parseAndLintSource(src, { maxBufferBytes: 32 << 20 }),
                     () => ez.parseSource(src, { maxBufferBytes: 1 << 20 })]) {
      try { f(); errs.push(null); } catch (e) { errs.push([e.code, /maxBufferBytes limit of \\d+ bytes was reached/.test(e.message)]); }
    }
    // Within the limit, the same source parses.
    const ok = ez.parseSource(src, { maxBufferBytes: 256 << 20 }).buffer.byteLength <= 256 << 20;
    return { errs, ok };
  `);
  expect(out).toEqual({
    errs: [["EZ_SOURCE_TOO_LARGE", true], ["EZ_SOURCE_TOO_LARGE", true], ["EZ_SOURCE_TOO_LARGE", true]],
    ok: true,
  });
}, 60_000);

test("maxBufferBytes caps the file APIs too, also when the file is larger than the first buffer", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-limit-"));
  try {
    const file = path.join(dir, "dense.js");
    fs.writeFileSync(file, "a+b;\n".repeat(100_000));
    const out = run(`
      const file = ${JSON.stringify(file)};
      const codes = [];
      for (const api of ["parse", "parseAndLintNative"]) {
        try { ez[api](file, { maxBufferBytes: 32 << 20 }); codes.push(null); } catch (e) { codes.push(e.code); }
        const r = ez[api](file);
        const ast = r.ast || r;
        codes.push(new DataView(ast.buffer).getUint32(8, true));
      }
      return codes;
    `);
    expect(out).toEqual(["EZ_SOURCE_TOO_LARGE", 400_001, "EZ_SOURCE_TOO_LARGE", 400_001]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);

test("a failure that is not for lack of room is not retried", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-invalid-"));
  try {
    const out = run(`
      const dir = ${JSON.stringify(dir)};
      // Reading a directory fails: reported as invalid, nothing measured.
      const buf = new ArrayBuffer(1 << 20);
      const used = b.parseFile(buf, dir, 0);
      const dv = new DataView(buf);
      // Bad source range: same.
      const buf2 = new ArrayBuffer(1 << 20);
      const used2 = b.parse(buf2, 8, 4, 0);
      const dv2 = new DataView(buf2);
      let msg = null;
      try { ez.parse(dir); } catch (e) { msg = e.message; }
      return [used, dv.getUint32(0, true), dv.getUint32(4, true), used2, dv2.getUint32(4, true), msg];
    `);
    expect(out).toEqual([0, 0, 2, 0, 2, `ez: parse failed: ${dir}`]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}, 60_000);

test("parseSourceIntoBuffer / parseAndLintSourceIntoBuffer report the size they need", () => {
  const out = run(`
    const src = ${DENSE};
    const res = [];
    for (const api of ["parseSourceIntoBuffer", "parseAndLintSourceIntoBuffer"]) {
      let err = null;
      try { ez[api](src, new ArrayBuffer(8 << 20)); } catch (e) { err = e; }
      const r = ez[api](src, new ArrayBuffer(Math.ceil(err.neededBytes * 9 / 8)));
      res.push([err.code, err.neededBytes > 8 << 20, new DataView(r.ast.buffer).getUint32(8, true)]);
    }
    return res;
  `);
  expect(out).toEqual([["EZ_BUFFER_TOO_SMALL", true, 400_001], ["EZ_BUFFER_TOO_SMALL", true, 400_001]]);
}, 60_000);

test("a shared buffer grown for a large parse is dropped afterwards", () => {
  const out = run(`
    const big = ez.parseSource(${DENSE});
    const small = ez.parseSource("let x = 1;");
    return [big.buffer.byteLength > 64 << 20, small.buffer.byteLength, small.buffer === big.buffer];
  `);
  expect(out).toEqual([true, 4 << 20, false]);
}, 60_000);
