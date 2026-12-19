"use strict";

// Run with Node. Set EZ_TEST_TS_PROJECT_NODE_MODULES to a node_modules directory
// containing TypeScript 7.1.2 and its platform binary to exercise the project cases.
const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { test } = require("node:test");

const cli = path.resolve(__dirname, "../../js/bin/ez.js");
const modules = process.env.EZ_TEST_TS_PROJECT_NODE_MODULES;
const config = JSON.stringify({
  compilerOptions: { target: "ES2022", module: "ESNext", moduleResolution: "Bundler", strict: true, types: [] },
  include: ["local.ts", "cross.ts", "provider.ts"],
});

function fixture(t, files) {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), "ez-ts-project-cli-"));
  t.after(() => fs.rmSync(cwd, { recursive: true, force: true }));
  for (const [name, text] of Object.entries(files)) fs.writeFileSync(path.join(cwd, name), text);
  return {
    run(...args) {
      const result = spawnSync(process.execPath, [cli, "lint", "--json", ...args], { cwd, encoding: "utf8" });
      assert.ifError(result.error);
      assert.equal(result.signal, null);
      return result;
    },
    installRuntime() {
      fs.symlinkSync(path.resolve(modules), path.join(cwd, "node_modules"), "junction");
    },
  };
}

test("default and syntax-only lint run without loading a TS project", t => {
  const { run } = fixture(t, {
    "eslint.config.cjs": 'module.exports = { rules: { "no-debugger": "warn" } };',
    "example.js": "debugger;",
    "example.ts": "debugger;",
  });
  const baseline = run("example.js", "example.ts");
  const opted = run("--ts-project", "missing.json", "example.js", "example.ts");
  assert.equal(baseline.status, 0, baseline.stderr);
  assert.equal(opted.status, 0, opted.stderr);
  assert.deepEqual(JSON.parse(opted.stdout), JSON.parse(baseline.stdout));
  assert.equal(JSON.parse(opted.stdout).length, 2);
});

test("configured TS project adds cross-file reports and keeps local spans and directives", { skip: !modules }, t => {
  const { run, installRuntime } = fixture(t, {
    "eslint.config.cjs": 'module.exports = { rules: { "no-floating-promises": "warn" } };',
    "tsconfig.json": config,
    "provider.ts": [
      "export const imported = () => Promise.resolve(42);",
      "export const plain = () => 42;",
      "export type Job = Promise<number>;",
      "export const alias = (): Job => imported();",
      "export const service = { run: () => imported() };",
    ].join("\n"),
    "cross.ts": [
      'import { imported, plain, alias, service } from "./provider.js";',
      'import { imported as extensionless } from "./provider";',
      "imported();",
      "extensionless();",
      "alias();",
      "service.run();",
      "plain();",
      "void imported();",
      "await imported();",
      "imported().catch(() => {});",
      "imported().catch(() => {}).finally(() => {});",
      "const stored = imported();",
      "// ez-disable-next-line no-floating-promises",
      "imported();",
      'const fakeDirective = "/* ez-disable no-floating-promises */";',
      "imported().catch(undefined);",
      "/* ez-disable no-floating-promises */",
      "imported();",
      "/* ez-enable no-floating-promises */",
      "imported();",
    ].join("\n"),
    "local.ts": [
      "export {};",
      "const local = (): Promise<number> => Promise.resolve(1);",
      "declare function maybe(): Promise<number> | number;",
      "local();",
      "Promise.resolve(1);",
      "/* é😀 */ local();",
      "maybe();",
      "void local();",
      "await local();",
      "local().catch(() => {});",
      "local().then(undefined, () => {});",
      "local().then(undefined);",
      "local().finally(() => {});",
      "Promise.resolve(1).catch(undefined);",
      "// ez-disable-next-line no-floating-promises",
      "local();",
      "[local()];",
    ].join("\r\n"),
  });
  installRuntime();
  const baseline = run("cross.ts", "local.ts");
  assert.equal(baseline.status, 0, baseline.stderr);
  assert.ok(JSON.parse(baseline.stdout).every(({ file }) => file !== "cross.ts"));
  const result = run("--ts-project", "tsconfig.json", "cross.ts", "local.ts");
  assert.equal(result.status, 0, result.stderr);
  const rows = JSON.parse(result.stdout);
  assert.deepEqual(rows.map(({ file, diagnostics }) => [path.basename(file), diagnostics.map(d => [
    d.ruleId, d.messageId, d.severity, d.line, d.column, d.endLine, d.endColumn,
  ])]), [
    ["cross.ts", [
      ["no-floating-promises", "floatingVoid", 1, 3, 1, 3, 12],
      ["no-floating-promises", "floatingVoid", 1, 4, 1, 4, 17],
      ["no-floating-promises", "floatingVoid", 1, 5, 1, 5, 9],
      ["no-floating-promises", "floatingVoid", 1, 6, 1, 6, 15],
      ["no-floating-promises", "floatingUselessRejectionHandlerVoid", 1, 16, 1, 16, 29],
      ["no-floating-promises", "floatingVoid", 1, 20, 1, 20, 12],
    ]],
    ["local.ts", [
      ["no-floating-promises", "floatingVoid", 1, 4, 1, 4, 9],
      ["no-floating-promises", "floatingVoid", 1, 5, 1, 5, 20],
      ["no-floating-promises", "floatingVoid", 1, 6, 11, 6, 19],
      ["no-floating-promises", "floatingVoid", 1, 7, 1, 7, 9],
      ["no-floating-promises", "floatingVoid", 1, 12, 1, 12, 25],
      ["no-floating-promises", "floatingVoid", 1, 13, 1, 13, 27],
      ["no-floating-promises", "floatingUselessRejectionHandlerVoid", 1, 14, 1, 14, 37],
      ["no-floating-promises", "floatingPromiseArrayVoid", 1, 17, 1, 17, 11],
    ]],
  ]);
  const [crossFile, local] = rows.map(row => row.diagnostics);
  const floatingMessage = "Promises must be awaited, end with a call to .catch, end with a call to .then with a rejection handler" +
    " or be explicitly marked as ignored with the `void` operator.";
  assert.equal(crossFile[0].message, floatingMessage);
  assert.equal(crossFile[4].message, `${floatingMessage} A rejection handler that is not a function will be ignored.`);
  for (const diagnostic of crossFile) {
    const native = local.find(d => d.messageId === diagnostic.messageId);
    assert.ok(native?.message, diagnostic.messageId);
    assert.equal(diagnostic.message, native.message);
  }
});

test("missing TypeScript and incompatible CLI modes fail visibly", t => {
  const { run } = fixture(t, {
    "tsconfig.json": config, "local.ts": "export {};",
  });
  const missing = run("--ts-project", "missing.json", "local.ts");
  assert.equal(missing.status, 2, missing.stderr);
  assert.match(missing.stderr, /config file not found/);
  const dependency = run("--ts-project", "tsconfig.json", "local.ts");
  assert.equal(dependency.status, 2, dependency.stderr);
  assert.match(dependency.stderr, /install typescript@7\.1\.2/);
  const fix = run("--fix", "--ts-project", "tsconfig.json", "local.ts");
  assert.equal(fix.status, 2, fix.stderr);
  assert.match(fix.stderr, /cannot be combined with --fix/);
});

test("the public CLI fails on project and mapping errors only when relevant", { skip: !modules }, t => {
  const parenthesizedImport = 'import { work } from "./work.js";\n(work());';
  const { run, installRuntime } = fixture(t, {
    "tsconfig.json": JSON.stringify({
      ...JSON.parse(config),
      include: ["local.ts", "suppressed.ts", "native.ts", "handler.ts", "provider.ts", "work.ts"],
    }),
    "eslint.config.cjs": 'module.exports = { rules: { "no-floating-promises": "warn" } };',
    "broken.json": '{"compilerOptions":{"target":"invalid"},"files":["local.ts"]}',
    "local.ts": parenthesizedImport,
    "suppressed.ts": parenthesizedImport.replace("\n", "\n// ez-disable-next-line no-floating-promises\n"),
    "native.ts": "export {};\n(Promise.resolve(1));",
    "provider.ts": 'import { work } from "./missing.js";\nwork();',
    "work.ts": "export const work = () => Promise.resolve(1);",
    "handler.ts": 'import { work } from "./work.js";\nwork().catch(missingHandler);',
    "outside.ts": "export {};",
  });
  installRuntime();
  const outside = run("--ts-project=tsconfig.json", "outside.ts");
  assert.equal(outside.status, 2, outside.stderr);
  assert.match(outside.stderr, /outside configured project/);
  const badConfig = run("--ts-project", "broken.json", "local.ts");
  assert.equal(badConfig.status, 2, badConfig.stderr);
  assert.match(badConfig.stderr, /broken\.json: TS\d+/);
  const mapping = run("--ts-project", "tsconfig.json", "local.ts");
  assert.equal(mapping.status, 2, mapping.stderr);
  assert.match(mapping.stderr, /could not map expression in .*local\.ts/);
  const suppressed = run("--ts-project", "tsconfig.json", "suppressed.ts");
  assert.equal(suppressed.status, 0, suppressed.stderr);
  assert.deepEqual(JSON.parse(suppressed.stdout), []);
  const native = run("--ts-project", "tsconfig.json", "native.ts");
  assert.equal(native.status, 0, native.stderr);
  assert.deepEqual(JSON.parse(native.stdout)[0].diagnostics.map(d => [d.ruleId, d.messageId]),
    [["no-floating-promises", "floatingVoid"]]);
  const unresolved = run("--ts-project", "tsconfig.json", "provider.ts");
  assert.equal(unresolved.status, 2, unresolved.stderr);
  assert.match(unresolved.stderr, /unresolved expression type in .*provider\.ts/);
  const handler = run("--ts-project", "tsconfig.json", "handler.ts");
  assert.equal(handler.status, 2, handler.stderr);
  assert.match(handler.stderr, /unresolved rejection handler in .*handler\.ts/);
});

test("the pilot honors rule severity and rejects unsupported options", { skip: !modules }, t => {
  const { run, installRuntime } = fixture(t, {
    "tsconfig.json": config,
    "provider.ts": "export const work = () => Promise.resolve(1);",
    "local.ts": 'import { work } from "./provider.js";\nwork();',
    "error.cjs": 'module.exports = { rules: { "no-floating-promises": "error" } };',
    "off.cjs": 'module.exports = { rules: { "no-floating-promises": "off" } };',
    "custom.cjs": 'module.exports = { rules: { "no-floating-promises": ["warn", { ignoreVoid: false }] } };',
  });
  installRuntime();
  const error = run("--config", "error.cjs", "--ts-project", "tsconfig.json", "local.ts");
  assert.equal(error.status, 1, error.stderr);
  assert.equal(JSON.parse(error.stdout)[0].diagnostics[0].severity, 2);
  const off = run("--config", "off.cjs", "--ts-project", "missing.json", "local.ts");
  assert.equal(off.status, 0, off.stderr);
  assert.deepEqual(JSON.parse(off.stdout), []);
  const custom = run("--config", "custom.cjs", "--ts-project", "tsconfig.json", "local.ts");
  assert.equal(custom.status, 2, custom.stderr);
  assert.match(custom.stderr, /requires default no-floating-promises options/);
});
