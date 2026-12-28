"use strict";

const { test, expect } = require("bun:test");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

test("Bun iterative fix continues after a file exhausts native lint scratch", () => {
  const root = path.resolve(__dirname, "../..");
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ezlint-fix-"));
  try {
    // The CLI imports bundled rule descriptors from the ESLint submodule path.
    // Supply the installed ESLint package at that path in the test layout.
    const entryDir = path.join(dir, "src/bun");
    const conformanceDir = path.join(dir, "tests/conformance");
    fs.mkdirSync(entryDir, { recursive: true });
    fs.mkdirSync(conformanceDir, { recursive: true });
    for (const name of ["lint.js", "lint-worker.js", "recommended-rules.js"]) {
      fs.copyFileSync(path.join(root, "src/bun", name), path.join(entryDir, name));
    }
    const jsDir = path.join(root, "js");
    const eslintDir = path.dirname(require.resolve("eslint/package.json", { paths: [jsDir] }));
    fs.symlinkSync(jsDir, path.join(dir, "js"), "junction");
    fs.symlinkSync(eslintDir, path.join(conformanceDir, "eslint"), "junction");

    const config = path.join(dir, "eslint.config.cjs");
    fs.writeFileSync(config, 'module.exports = { rules: { eqeqeq: "error" } };\n');
    const dense = path.join(dir, "a-dense.ts");
    const later = path.join(dir, "z-small.ts");
    const fixable = 'typeof value == "string";\n';
    const fixed = 'typeof value === "string";\n';
    const original = "f<A<B<C>>>();".repeat(16000) + fixable;
    for (const workers of [0, 2]) {
      for (const mode of ["--fix", "--fix-dry-run"]) {
        fs.writeFileSync(dense, original);
        fs.writeFileSync(later, fixable);
        const result = spawnSync(process.execPath, [
          path.join(entryDir, "lint.js"), `--workers=${workers}`, "--config", config, mode, dense, later,
        ], { cwd: dir, encoding: "utf8", timeout: 30_000 });

        expect({ workers, mode, status: result.status, signal: result.signal, error: result.error }).toEqual({
          workers, mode, status: 1, signal: null, error: undefined,
        });
        expect(result.stderr).toContain(`ezlint: ${dense}: ez: native lint could not complete with the allocated scratch buffer\n`);
        expect(fs.readFileSync(dense, "utf8")).toBe(original);
        expect(fs.readFileSync(later, "utf8")).toBe(mode === "--fix" ? fixed : fixable);
        if (mode === "--fix-dry-run") expect(result.stderr).toContain(`ezlint: ${later}: would fix 1 diag(s) over 1 pass(es)`);
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}, 45_000);
