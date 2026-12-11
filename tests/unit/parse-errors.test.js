"use strict";
// A file that doesn't parse must lint the way ESLint lints it: one fatal
// "Parsing error" at the parser's position, severity 2, no rule diagnostics,
// and --fix never rewrites it.
const { test, expect, beforeAll, afterAll } = require("bun:test");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawnSync } = require("child_process");
const { lint, lintSource, fix, fixSource, createFileLinter } = require("../../js/api");

const EZ_CLI = path.resolve(__dirname, "../../bin/ez.js");
// The CLI is a Node script; fall back to the running runtime (bun) without node.
const RUNTIME = (typeof Bun !== "undefined" && Bun.which("node")) || process.execPath;

// no-undef: a JS rule that would report on the recovered AST of `var c = ;`.
// no-extra-semi: a fixable rule that would rewrite `;;`.
const RULES = { "no-undef": "warn", "no-extra-semi": "error", "no-debugger": "error" };

const BROKEN_SRC = "var a = 1;;\nif (a == 1) {\nvar c = ;\n";
const GOOD_SRC = "var b = 1;;\n";

let dir;
// Fresh copies per test so --fix runs can't leak into each other.
function writeFixtures(name) {
  const d = fs.mkdtempSync(path.join(dir, `${name}-`));
  const broken = path.join(d, "broken.js");
  const good = path.join(d, "good.js");
  fs.writeFileSync(broken, BROKEN_SRC);
  fs.writeFileSync(good, GOOD_SRC);
  fs.writeFileSync(path.join(d, "eslint.config.mjs"), `export default [{ rules: ${JSON.stringify(RULES)} }];\n`);
  return { d, broken, good };
}

const config = () => ({ cwd: dir, rules: RULES });

const FATAL = {
  ruleId: null,
  fatal: true,
  severity: 2,
  message: "Parsing error: Expected expression",
  line: 3,
  column: 9,
};

beforeAll(() => { dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-parse-errors-")); });
afterAll(() => { fs.rmSync(dir, { recursive: true, force: true }); });

test("lint(): a file that doesn't parse gets one fatal Parsing error and no rule diagnostics", async () => {
  const { broken } = writeFixtures("lint");
  const results = await lint([broken], config());
  expect(results).toEqual([{ file: broken, diagnostics: [FATAL] }]);
});

test("lint(): mixed good and broken files: only the broken one fails", async () => {
  const { good, broken } = writeFixtures("mixed");
  const results = await lint([good, broken], { ...config(), includeClean: true });
  const byFile = Object.fromEntries(results.map(r => [r.file, r.diagnostics]));
  expect(byFile[broken]).toEqual([FATAL]);
  // The good file still gets its normal rule diagnostics, none fatal.
  expect(byFile[good].map(d => d.ruleId)).toEqual(["no-extra-semi"]);
  expect(byFile[good].some(d => d.fatal)).toBe(false);
});

test("lint(): a parse error after a good file resets per file (shared buffer)", async () => {
  const { good, broken } = writeFixtures("order");
  // broken.js sorts before good.js, so this also checks good.js after a failure.
  const results = await lint([broken, good], { ...config(), includeClean: true });
  expect(results.map(r => [path.basename(r.file), r.diagnostics.some(d => d.fatal)]))
    .toEqual([["broken.js", true], ["good.js", false]]);
});

test("large files (>100 KB, the streaming parse path) report the error too", async () => {
  // Comment padding keeps the AST small; the parse error is on line 1201.
  const src = ("// " + "x".repeat(97) + "\n").repeat(1200) + "var c = ;\n";
  expect(src.length).toBeGreaterThan(100 * 1024);
  const d = fs.mkdtempSync(path.join(dir, "large-"));
  const file = path.join(d, "large.js");
  fs.writeFileSync(file, src);
  const expected = { ...FATAL, line: 1201 };
  expect(await lint([file], config())).toEqual([{ file, diagnostics: [expected] }]);
  expect(await lintSource(src, { ...config(), filename: "large.js" })).toEqual([expected]);
});

test("fix(): leaves a broken file byte-identical and reports it", async () => {
  const { good, broken } = writeFixtures("fix");
  const before = fs.readFileSync(broken);
  const { results, fixedFiles } = await fix([good, broken], config());
  expect(fs.readFileSync(broken).equals(before)).toBe(true);
  expect(fixedFiles).toEqual([good]);
  expect(fs.readFileSync(good, "utf8")).toBe("var b = 1;\n");
  expect(results).toEqual([{ file: broken, diagnostics: [FATAL] }]);
});

test("lintSource() and fixSource(): fatal Parsing error, source untouched", async () => {
  const opts = { ...config(), filename: "broken.js" };
  expect(await lintSource(BROKEN_SRC, opts)).toEqual([FATAL]);
  const { fixed, remaining } = await fixSource(BROKEN_SRC, opts);
  expect(fixed).toBe(BROKEN_SRC);
  expect(remaining).toEqual([FATAL]);
});

test("createFileLinter(): per-file helper reports the fatal Parsing error", async () => {
  const { broken, good } = writeFixtures("filelinter");
  const lintFile = await createFileLinter(config());
  expect(lintFile(broken)).toEqual([FATAL]);
  expect(lintFile(good).some(d => d.fatal)).toBe(false);
});

test("lintSource(): column counts UTF-16 units and skips the BOM", async () => {
  // "é" is one UTF-16 unit, "😀" two; the error is at the `;` after `var c = `.
  const src = "\uFEFFconst s = \"é😀\"; var c = ;\n";
  const diags = await lintSource(src, { ...config(), filename: "mb.js" });
  expect(diags).toEqual([{ ...FATAL, line: 1, column: 26 }]);
});

test("files parse with ESLint's default sourceType: no false Parsing errors", async () => {
  const d = fs.mkdtempSync(path.join(dir, "sourcetype-"));
  const files = {
    // module: import/export and top-level await
    "esm.js": "import x from \"a\";\nexport const y = await x;\n",
    "esm.mjs": "export default 1;\n",
    "esm.ts": "import type { T } from \"a\";\nexport const t: T | null = null;\n",
    // commonjs is not strict: `with` parses (it would be fatal in a .js file)
    "cjs.cjs": "with (Math) module.exports = PI;\n",
  };
  const paths = Object.keys(files).map(name => {
    const p = path.join(d, name);
    fs.writeFileSync(p, files[name]);
    return p;
  });
  const results = await lint(paths, { cwd: dir, rules: { "no-debugger": "error" } });
  expect(results).toEqual([]);
  for (const name of Object.keys(files)) {
    expect(await lintSource(files[name], { cwd: dir, filename: name, rules: { "no-debugger": "error" } })).toEqual([]);
  }
  // Module code is strict: `with` is a parse error in a .js file, as in ESLint.
  const withDiags = await lintSource("with (a) {}\n", { ...config(), filename: "w.js" });
  expect(withDiags.map(x => [x.fatal, x.line, x.column])).toEqual([[true, 1, 1]]);
});

function runCli(args, cwd) {
  return spawnSync(RUNTIME, [EZ_CLI, ...args], { cwd, encoding: "utf8" });
}

test("CLI: ez lint exits 1 and prints the Parsing error", () => {
  const { d } = writeFixtures("cli");
  const r = runCli(["lint", "broken.js"], d);
  expect(r.status).toBe(1);
  expect(r.stdout).toContain("3:9");
  expect(r.stdout).toContain("Parsing error: Expected expression");
  expect(r.stdout).not.toContain("no-undef");
});

test("CLI: ez lint --json on good + broken files", () => {
  const { d } = writeFixtures("cli-json");
  const r = runCli(["lint", "--json", "good.js", "broken.js"], d);
  expect(r.status).toBe(1);
  const out = JSON.parse(r.stdout);
  const broken = out.find(x => x.file === "broken.js");
  expect(broken.diagnostics).toEqual([FATAL]);
  const good = out.find(x => x.file === "good.js");
  expect(good.diagnostics.map(x => [x.ruleId, x.fatal])).toEqual([["no-extra-semi", undefined]]);
});

test("CLI: ez lint --fix never writes a broken file", () => {
  const { d, broken, good } = writeFixtures("cli-fix");
  const before = fs.readFileSync(broken);
  const r = runCli(["lint", "-c", "eslint.config.mjs", "--fix", "good.js", "broken.js"], d);
  expect(r.status).toBe(1);
  expect(fs.readFileSync(broken).equals(before)).toBe(true);
  expect(fs.readFileSync(good, "utf8")).toBe("var b = 1;\n");
  expect(r.stderr).toContain("Fixed 1 file(s)");
});
