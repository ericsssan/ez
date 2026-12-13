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

test("#41: a retry capped at maxBufferBytes that still runs out of room is 'source too large'", () => {
  // The real repro (max = need + 64) fails on some platforms and fits on
  // others; either way it is never "invalid source".
  const real = run(`
    const src = ${DENSE};
    let need = 0;
    try { ez.parseSourceIntoBuffer(src, new ArrayBuffer(8 << 20)); } catch (e) { need = e.neededBytes; }
    const res = [];
    for (const f of [ez.parseSource, ez.parseAndLintSource]) {
      try { f(src, { maxBufferBytes: need + 64 }); res.push("ok"); } catch (e) { res.push(e.code || e.message); }
    }
    return [need > 8 << 20, res];
  `);
  expect(real[0]).toBe(true);
  for (const r of real[1]) expect(["ok", "EZ_SOURCE_TOO_LARGE"]).toContain(r);

  // Deterministic: the native side fails the retry with each failure code.
  const out = run(`
    const res = [];
    for (const api of ["parse", "parseAndLint"]) {
      const real = b[api];
      try {
        for (const retryCode of [1, 3, 2]) {
          let calls = 0;
          b[api] = (buf) => {
            const dv = new DataView(buf);
            // First attempt: needs 1 MiB. Retry: FAIL_TOO_LARGE writes the limit.
            dv.setUint32(0, calls === 0 ? 1 << 20 : 3 << 20, true);
            dv.setUint32(4, calls++ === 0 ? 1 : retryCode, true);
            return 0;
          };
          const f = api === "parse" ? ez.parseSource : ez.parseAndLintSource;
          try { f("let x = 1;", { maxBufferBytes: 4 << 20 }); res.push("ok"); } catch (e) { res.push(e.code || e.message, e.neededBytes); }
          res.push(calls);
        }
      } finally {
        b[api] = real;
      }
    }
    return res;
  `);
  // A failed retry reports the size it ran out at (FAIL_NEED_BYTES) or, when
  // its scratch block could not be reserved, the size the first attempt measured.
  expect(out).toEqual([
    "EZ_SOURCE_TOO_LARGE", 3 << 20, 2, "EZ_SOURCE_TOO_LARGE", 1 << 20, 2, "ez: parse failed (invalid source)", null, 2,
    "EZ_SOURCE_TOO_LARGE", 3 << 20, 2, "EZ_SOURCE_TOO_LARGE", 1 << 20, 2, "ez: parseAndLintSource failed (invalid source)", null, 2,
  ]);
}, 60_000);

test("#41: the parse-into-buffer APIs set the native limit from their own options", () => {
  const out = run(`
    const src = ${DENSE};
    const res = [];
    for (const api of ["parseSourceIntoBuffer", "parseAndLintSourceIntoBuffer"]) {
      try { ez.parseSource(src, { maxBufferBytes: 2 << 20 }); } catch (_) {}
      try { ez[api](src, new ArrayBuffer(8 << 20)); res.push(null); } catch (e) { res.push([e.code, e.neededBytes > 8 << 20]); }
      try { ez[api](src, new ArrayBuffer(8 << 20), { maxBufferBytes: 2 << 20 }); res.push(null); } catch (e) { res.push([e.code, e.neededBytes]); }
    }
    return res;
  `);
  expect(out).toEqual([
    ["EZ_BUFFER_TOO_SMALL", true], ["EZ_SOURCE_TOO_LARGE", 0],
    ["EZ_BUFFER_TOO_SMALL", true], ["EZ_SOURCE_TOO_LARGE", 0],
  ]);
}, 60_000);

test("#41: maxBufferBytes floors first and must be at least HEADER_SIZE", () => {
  const out = run(`
    const res = [];
    for (const v of [0.5, 1, ez.HEADER_SIZE - 0.5, ez.HEADER_SIZE + 0.5, 4 << 20, NaN, Infinity]) {
      try { ez.parseSource("let x = 1;", { maxBufferBytes: v }); res.push("ok"); } catch (e) { res.push(e.name === "TypeError" ? "TypeError" : e.code); }
    }
    return res;
  `);
  // Infinity is the 2^31 maximum; NaN is rejected.
  expect(out).toEqual(["TypeError", "TypeError", "TypeError", "EZ_SOURCE_TOO_LARGE", "ok", "TypeError", "ok"]);
}, 60_000);

test("#43: the native parse writes FAIL_NEED_BYTES / FAIL_TOO_LARGE itself (no stub)", () => {
  // The JS retry hands the same native entry point a buffer; drive it directly
  // so the failure words come from napi.zig, not from a stubbed binding.
  const out = run(`
    const src = Buffer.from(${DENSE});
    const call = (bufBytes, max) => {
      b.setMaxBufferBytes(max);
      const buf = new ArrayBuffer(bufBytes);
      const start = bufBytes - src.length;
      new Uint8Array(buf).set(src, start);
      const used = b.parse(buf, start, src.length, 0);
      const dv = new DataView(buf);
      return [used, dv.getUint32(0, true), dv.getUint32(4, true)];
    };
    const small = 8 << 20;
    const needRes = call(small, 512 << 20);
    const tooLarge = call(small, 4 << 20);
    b.setMaxBufferBytes(512 << 20);
    return [needRes[0], needRes[2], needRes[1] > small, tooLarge[0], tooLarge[2], tooLarge[1]];
  `);
  expect(out).toEqual([0, 1, true, 0, 3, 4 << 20]);
}, 60_000);
