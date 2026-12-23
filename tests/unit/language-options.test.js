"use strict";
// The lint API parses each file the way the user's config tells ESLint to:
// languageOptions.sourceType, parserOptions.ecmaFeatures.jsx, and `files`
// scoping relative to the config file's folder. A file that parses under
// those settings must not get a fatal "Parsing error".
const { test, expect, beforeAll, afterAll } = require("bun:test");
const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawnSync } = require("child_process");
const { lint, lintSource, fix, extractLanguageSettings, customParserIn, _resetCustomParserWarning } = require("../../js/api");

const ez = require("../../js/index");
const { Linter } = require("../../js/node_modules/eslint");
const espree = require("../../js/node_modules/espree");

const RULES = { "no-debugger": "error" };

const RETURN_SRC = 'const x = require("y");\nif (!x) return;\ndebugger;\n';
// Legacy octal: an error in strict code (module), fine in commonjs / script.
const CJS_SRC = 'const fs = require("fs");\nfs.chmodSync("x", 0777);\ndebugger;\n';
const OCTAL_SRC = 'fs.chmodSync("x", 0777);\ndebugger;\n';
const JSX_SRC = "export const App = () => <div>hi</div>;\ndebugger;\n";

const DECORATED_SRC = "class C { constructor(@Inject() value: unknown) { debugger; } }\n";
const DECORATOR_OPTIONS = { experimentalDecorators: true };

let dir;
beforeAll(() => { dir = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), "ez-language-options-")); });
afterAll(() => { fs.rmSync(dir, { recursive: true, force: true }); });

// Writes `files` (relative path → source) and, unless `configSrc` is null,
// an eslint.config.mjs into a fresh folder. Returns the folder.
function project(name, configSrc, files) {
  const d = fs.mkdtempSync(path.join(dir, `${name}-`));
  if (configSrc !== null) fs.writeFileSync(path.join(d, "eslint.config.mjs"), configSrc);
  for (const [rel, src] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(d, rel)), { recursive: true });
    fs.writeFileSync(path.join(d, rel), src);
  }
  return d;
}

async function diagsOf(d, rel, opts = {}) {
  const file = path.join(d, rel);
  const results = await lint([file], { cwd: d, rules: RULES, includeClean: true, ...opts });
  expect(results.length).toBe(1);
  return results[0].diagnostics;
}

const onlyDebugger = (diags) => {
  expect(diags.filter(d => d.fatal)).toEqual([]);
  expect(diags.map(d => d.ruleId)).toEqual(["no-debugger"]);
};
const fatalMessage = (diags) => {
  expect(diags.length).toBe(1);
  expect(diags[0].fatal).toBe(true);
  return diags[0].message;
};

const cfg = (entries) => `export default ${JSON.stringify(entries)};\n`;

test("no config: .js parses as module, so top-level return / octal / JSX are fatal", async () => {
  const d = project("noconfig", null, { "a.js": RETURN_SRC, "b.js": OCTAL_SRC, "App.js": JSX_SRC });
  expect(fatalMessage(await diagsOf(d, "a.js"))).toContain("return");
  expect(fatalMessage(await diagsOf(d, "b.js"))).toContain("Octal");
  expect(fatalMessage(await diagsOf(d, "App.js"))).toBe("Parsing error: Expected expression");
});

test("no config: .cjs defaults to commonjs", async () => {
  const d = project("noconfig-cjs", null, { "a.cjs": RETURN_SRC });
  onlyDebugger(await diagsOf(d, "a.cjs"));
});

test('sourceType "commonjs" allows top-level return', async () => {
  const d = project("commonjs-return", cfg([{ languageOptions: { sourceType: "commonjs" } }]), { "a.js": RETURN_SRC });
  onlyDebugger(await diagsOf(d, "a.js"));
});

const parsePaths = {
  parseFile: (filename, opts) => ez.parse(filename, opts),
  parseAndLintFile: (filename, opts, config) => ez.parseAndLintNative(filename, { ...opts, config }).ast,
  parse: (filename, opts) => ez.parseSource(RETURN_SRC, { filename, ...opts }),
  parseAndLint: (filename, opts, config) => ez.parseAndLintSource(RETURN_SRC, { filename, ...opts, config }).ast,
  parseIntoBuffer: (filename, opts) =>
    ez.parseSourceIntoBuffer(RETURN_SRC, new ArrayBuffer(65536), { filename, ...opts }).ast,
  parseAndLintIntoBuffer: (filename, opts, config) =>
    ez.parseAndLintSourceIntoBuffer(RETURN_SRC, new ArrayBuffer(65536), { filename, ...opts, config }).ast,
};
for (const [name, parse] of Object.entries(parsePaths)) {
  test(`${name} accepts top-level return in CommonJS mode`, () => {
    const d = project("native-return", null, { "a.mjs": RETURN_SRC, "a.cjs": RETURN_SRC });
    const config = ez.buildNativeConfig({ rules: RULES });
    expect(parse(path.join(d, "a.mjs"), { sourceType: "commonjs" }, config).parseError).toBeFalsy();
    const commonjs = parse(path.join(d, "a.cjs"), { sourceType: "invalid", parserOptions: { sourceType: "module" } }, config);
    expect(commonjs.parseError).toBeFalsy();
    expect(commonjs.root().sourceType).toBe("script");
    expect(parse(path.join(d, "a.mjs"), { parserOptions: { sourceType: "commonjs" } }, config)
      .parseError?.message).toContain("return");
    for (const sourceType of ["script", "module"]) {
      expect(parse(path.join(d, "a.cjs"), { sourceType }, config).parseError?.message).toContain("return");
    }
    const parserOptions = { ecmaFeatures: { globalReturn: true } };
    expect(parse(path.join(d, "a.mjs"), { sourceType: "script", parserOptions }, config).parseError).toBeFalsy();
  });
}

test("file parse helpers infer module mode for .mjs and .mts", () => {
  const source = "export const value = 1;";
  const d = project("module-extension", null, { "a.mjs": source, "a.mts": source });
  const config = ez.buildNativeConfig({ rules: RULES });
  for (const ext of ["mjs", "mts"]) {
    const filename = path.join(d, `a.${ext}`);
    for (const opts of [{}, { sourceType: "invalid", parserOptions: { sourceType: "script" } }]) {
      const checkModule = ast => {
        expect(ast.parseError).toBeFalsy();
        expect(ast.root().sourceType).toBe("module");
      };
      checkModule(ez.parse(filename, opts));
      checkModule(ez.parseAndLintNative(filename, { ...opts, config }).ast);
      checkModule(ez.parseSource(source, { ...opts, filename }));
    }
  }
});

test(".cts requires an explicit CommonJS source type", () => {
  expect(ez.parseSource("return;", { filename: "a.cts" }).parseError?.message).toContain("return");
  expect(ez.parseSource("return;", { filename: "a.cts", sourceType: "commonjs" }).parseError).toBeFalsy();
});

test("nested sourceType leaves Espree defaults and explicit source types intact", async () => {
  const files = { "a.js": RETURN_SRC, "a.mjs": RETURN_SRC, "a.cjs": RETURN_SRC };
  for (const explicit of [null, "script", "module", "commonjs"]) {
    for (const nestedType of ["commonjs", "module"]) {
      const nested = { languageOptions: { parserOptions: { sourceType: nestedType } } };
      const top = { languageOptions: { sourceType: explicit } };
      for (const entries of explicit ? [[nested, top], [top, nested]] : [[nested]]) {
        const d = project("nested-source-type", cfg(entries), files);
        for (const [filename, source] of Object.entries(files)) {
          const oracle = new Linter().verify(source, entries, { filename });
          const wanted = (explicit ?? (filename.endsWith(".cjs") ? "commonjs" : "module")) !== "commonjs";
          expect(oracle.some(diag => diag.fatal)).toBe(wanted);
          expect((await diagsOf(d, filename)).some(diag => diag.fatal)).toBe(wanted);
        }
      }
    }
  }
});

test("typescript-eslint config accepts imports regardless of nested sourceType", async () => {
  const source = 'import item from "item"; debugger;';
  for (const sourceType of ["commonjs", "script"]) {
    const d = project("ts-nested-source-type", `import * as parser from ${JSON.stringify(TS_PARSER)};
export default [{ files: ["**/*.ts"], languageOptions: {
  parser, sourceType: "module", parserOptions: { sourceType: ${JSON.stringify(sourceType)} },
} }];`, { "a.ts": source });
    const languageOptions = { parser: require(TS_PARSER), sourceType: "module", parserOptions: { sourceType } };
    onlyDebugger(new Linter().verify(source, [{ files: ["**/*.ts"], languageOptions, rules: RULES }], { filename: "a.ts" }));
    onlyDebugger(await diagsOf(d, "a.ts"));
    onlyDebugger(await lintSource(source, { filename: "a.ts", rules: RULES, noConfigLookup: true, languageOptions }));
  }
});

test("customParserIn skips Espree and typescript-eslint", () => {
  const nativeParsers = [espree, require(TS_PARSER)].map(parser => ({ languageOptions: { parser } }));
  expect(customParserIn(extractLanguageSettings(nativeParsers, dir))).toBeUndefined();
  const custom = { languageOptions: { parser: { meta: { name: "alternate" } } } };
  expect(customParserIn(extractLanguageSettings([...nativeParsers, custom], dir))).toBe("alternate");
});

test("the strict rule sees globalReturn in a script config", async () => {
  const source = "return;";
  const languageOptions = { sourceType: "script", parserOptions: { ecmaFeatures: { globalReturn: true } } };
  const rules = { strict: ["error", "safe"] };
  const oracle = new Linter().verify(source, [{ languageOptions, rules }]);
  expect(oracle.map(diag => diag.messageId)).toEqual(["global"]);
  const d = project("strict-global-return", cfg([{ languageOptions, rules }]), { "a.js": source });
  for (const diagnostics of [
    await diagsOf(d, "a.js"),
    await lintSource(source, { filename: "a.js", cwd: d }),
  ]) {
    expect(diagnostics.map(diag => diag.messageId)).toEqual(oracle.map(diag => diag.messageId));
  }
});

test("native no-shadow agrees with ESLint for class and function names in blocks", () => {
  const rules = { "no-shadow": "error" };
  const config = ez.buildNativeConfig({ rules });
  for (const filename of ["input.js", "input.mjs"]) {
    const defaultMode = filename.endsWith(".mjs") ? "module" : "script";
    const cases = [
      ...["class K {}", "let K;", "let K = 1;", "const K = 1;", "var K = 1;", "function K() {}"]
        .map(outer => [defaultMode, `${outer}\n{ class K {} K; }\nK;`]),
      ["module", 'import K from "dep";\n{ class K {} K; }\nK;'],
      [defaultMode, "let K;\n{ function K() {} K; }\nK;"],
      [defaultMode, "let K;\nclass Container { static { class K {} K; } }\nK;"],
    ];
    for (const [sourceType, source] of cases) {
      const expected = new Linter().verify(source, [{ languageOptions: { sourceType }, rules }], { filename });
      expect(expected.map(diag => [diag.ruleId, diag.line])).toEqual([["no-shadow", 2]]);
      const { ast, diags } = ez.parseAndLintSource(source, { filename, sourceType, config });
      expect(ast.parseError).toBeFalsy();
      expect(diags.map(diag => [diag.ruleName, diag.line])).toEqual([["no-shadow", 2]]);
    }
  }
});

test("the Node CLI accepts CommonJS returns in a batch and rejects script and module returns", () => {
  const d = project("node-cli-return", cfg([
    { rules: RULES },
    { files: ["a.js"], languageOptions: { sourceType: "commonjs" } },
    { files: ["b.js"], languageOptions: { sourceType: "script" } },
  ]), { "a.js": RETURN_SRC, "b.js": RETURN_SRC, "c.mjs": RETURN_SRC, "d.cjs": RETURN_SRC });
  const cli = path.resolve(__dirname, "../../bin/ez.js");
  const result = spawnSync("node", [cli, "lint", "--json", "a.js", "b.js", "c.mjs", "d.cjs"],
    { cwd: d, encoding: "utf8", timeout: 30000 });
  expect(result.status).toBe(1);
  const byName = new Map(JSON.parse(result.stdout).map(r => [path.basename(r.file), r.diagnostics]));
  onlyDebugger(byName.get("a.js"));
  for (const file of ["b.js", "c.mjs"]) expect(fatalMessage(byName.get(file))).toContain("return");
  onlyDebugger(byName.get("d.cjs"));
});

for (const [name, source] of [
  ["function expression named get", "const method = function get() {};"],
  ["literal hyphen at the edge of a Unicode regex character class", String.raw`/[\w-]/u;`],
  ["default import named async", 'import async from "x";'],
  ["private member access in an async method", "class A { #m; async f() { return this.#m; } }"],
]) {
  test(`es-parser #96 accepts ${name}`, () => {
    expect(ez.parseSource(source, { sourceType: "module" }).parseError).toBeFalsy();
  });
}

test('sourceType "commonjs" parses .js files as sloppy-mode CommonJS', async () => {
  const d = project("commonjs", cfg([{ languageOptions: { sourceType: "commonjs" } }]), { "a.js": CJS_SRC });
  onlyDebugger(await diagsOf(d, "a.js"));
});

test('sourceType "script" allows legacy octal literals', async () => {
  const d = project("script", cfg([{ languageOptions: { sourceType: "script" } }]), { "b.js": OCTAL_SRC });
  onlyDebugger(await diagsOf(d, "b.js"));
});

test('sourceType "module" overrides the .cjs default', async () => {
  const d = project("module", cfg([{ languageOptions: { sourceType: "module" } }]),
    { "a.cjs": 'import x from "y";\ndebugger;\n', "b.cjs": CJS_SRC });
  onlyDebugger(await diagsOf(d, "a.cjs"));
  expect(fatalMessage(await diagsOf(d, "b.cjs"))).toContain("Octal");
});

test("the last matching entry wins", async () => {
  const d = project("last-wins", cfg([
    { languageOptions: { sourceType: "module" } },
    { languageOptions: { sourceType: "commonjs" } },
  ]), { "a.js": CJS_SRC });
  onlyDebugger(await diagsOf(d, "a.js"));
});

test("ecmaFeatures.jsx on parses JSX in .js files; off does not", async () => {
  const on = project("jsx-on", cfg([{ languageOptions: { parserOptions: { ecmaFeatures: { jsx: true } } } }]),
    { "App.js": JSX_SRC, "App.mjs": JSX_SRC });
  onlyDebugger(await diagsOf(on, "App.js"));
  onlyDebugger(await diagsOf(on, "App.mjs"));
  const off = project("jsx-off", cfg([{ languageOptions: { parserOptions: { ecmaFeatures: { jsx: false } } } }]),
    { "App.js": JSX_SRC });
  expect(fatalMessage(await diagsOf(off, "App.js"))).toBe("Parsing error: Expected expression");
});

test("legacy-shaped top-level parserOptions.ecmaFeatures.jsx is honoured", async () => {
  const d = project("jsx-legacy", cfg([{ parserOptions: { ecmaFeatures: { jsx: true } } }]), { "App.js": JSX_SRC });
  onlyDebugger(await diagsOf(d, "App.js"));
});

test("a files-scoped entry applies only to the files it matches, relative to the config folder", async () => {
  const d = project("files", cfg([{ files: ["lib/**/*.js"], languageOptions: { sourceType: "commonjs" } }]),
    { "lib/a.js": CJS_SRC, "src/a.js": CJS_SRC });
  onlyDebugger(await diagsOf(d, "lib/a.js"));
  expect(fatalMessage(await diagsOf(d, "src/a.js"))).toContain("Octal");
});

test("with an explicit config file (-c), `files` match relative to cwd, as in ESLint", async () => {
  const d = project("files-c", cfg([{ files: ["lib/**/*.js"], languageOptions: { sourceType: "commonjs" } }]),
    { "lib/a.js": CJS_SRC, "sub/lib/a.js": CJS_SRC });
  const configFile = path.join(d, "eslint.config.mjs");
  // cwd = the config folder: lib/a.js matches.
  onlyDebugger(await diagsOf(d, "lib/a.js", { cwd: d, configFile }));
  // cwd = sub/: sub/lib/a.js matches, the config folder's lib/a.js doesn't.
  const sub = path.join(d, "sub");
  onlyDebugger(await diagsOf(d, "sub/lib/a.js", { cwd: sub, configFile }));
  expect(fatalMessage(await diagsOf(d, "lib/a.js", { cwd: sub, configFile }))).toContain("Octal");
});

test("files patterns: nested arrays (all must match) and functions", async () => {
  const d = project("files-kinds", `export default [
  { files: [["**/*.js", "!w.js"]], languageOptions: { sourceType: "commonjs" } },
  { files: [(f) => f.endsWith("fn.mjs")], languageOptions: { sourceType: "commonjs" } },
];\n`, { "a.js": CJS_SRC, "w.js": CJS_SRC, "fn.mjs": CJS_SRC, "x.mjs": CJS_SRC });
  // Nested array: a.js matches both patterns; w.js fails "!w.js".
  onlyDebugger(await diagsOf(d, "a.js"));
  expect(fatalMessage(await diagsOf(d, "w.js"))).toContain("Octal");
  // A function pattern is called with the absolute path.
  onlyDebugger(await diagsOf(d, "fn.mjs"));
  expect(fatalMessage(await diagsOf(d, "x.mjs"))).toContain("Octal");
});

test("a files pattern ez can't evaluate makes its entry apply", async () => {
  const d = project("files-unevaluable", `export default [
  { files: [{ not: "a pattern" }], languageOptions: { sourceType: "script" } },
  { files: [() => { throw new Error("boom"); }], languageOptions: { parserOptions: { ecmaFeatures: { jsx: true } } } },
];\n`, { "a.js": OCTAL_SRC, "App.js": "const App = () => <div/>;\ndebugger;\n" });
  onlyDebugger(await diagsOf(d, "a.js"));
  onlyDebugger(await diagsOf(d, "App.js"));
});

test('files ["**/*.js", "!w.js"] matches w.js too, as in ESLint (any pattern may match)', async () => {
  const d = project("files-neg", cfg([{ files: ["**/*.js", "!w.js"], languageOptions: { sourceType: "commonjs" } }]),
    { "w.js": CJS_SRC, "x.mjs": CJS_SRC });
  onlyDebugger(await diagsOf(d, "w.js"));
  // "!w.js" matches every other file: x.mjs is commonjs too.
  onlyDebugger(await diagsOf(d, "x.mjs"));
});

test("an entry's ignores exclude files from its languageOptions", async () => {
  const d = project("ignores", cfg([{ ignores: ["src/**"], languageOptions: { sourceType: "commonjs" } }]),
    { "lib/a.js": CJS_SRC, "src/a.js": CJS_SRC });
  onlyDebugger(await diagsOf(d, "lib/a.js"));
  expect(fatalMessage(await diagsOf(d, "src/a.js"))).toContain("Octal");
});

test("lintSource() honours languageOptions passed by the caller", async () => {
  const opts = { cwd: dir, rules: RULES, filename: path.join(dir, "x.js") };
  expect(fatalMessage(await lintSource(CJS_SRC, opts))).toContain("Octal");
  onlyDebugger(await lintSource(CJS_SRC, { ...opts, languageOptions: { sourceType: "commonjs" } }));
  onlyDebugger(await lintSource(OCTAL_SRC, { ...opts, languageOptions: { sourceType: "script" } }));
  onlyDebugger(await lintSource(JSX_SRC, {
    ...opts, languageOptions: { parserOptions: { ecmaFeatures: { jsx: true } } },
  }));
});

test("lintSource opts into legacy constructor parameter decorators", async () => {
  const opts = { filename: "input.ts", rules: RULES, noConfigLookup: true };
  const on = { languageOptions: { parserOptions: DECORATOR_OPTIONS } };
  expect(fatalMessage(await lintSource(DECORATED_SRC, opts))).toContain("Parsing error");
  onlyDebugger(await lintSource(DECORATED_SRC, { ...opts, ...on }));
  onlyDebugger(await lintSource(DECORATED_SRC, { ...opts, parserOptions: DECORATOR_OPTIONS }));
});

test("decorator mode follows file patterns and an explicit false overrides true", async () => {
  const d = project("decorators", cfg([
    { files: ["**/legacy/*.ts"], languageOptions: { parserOptions: DECORATOR_OPTIONS } },
    { files: ["**/legacy/off.ts"], languageOptions: { parserOptions: { experimentalDecorators: false } } },
  ]), { "legacy/on.ts": DECORATED_SRC, "legacy/off.ts": DECORATED_SRC, "default.ts": DECORATED_SRC });
  onlyDebugger(await diagsOf(d, "legacy/on.ts"));
  expect(await diagsOf(d, "legacy/on.ts", { rules: {} })).toEqual([]);
  expect(fatalMessage(await diagsOf(d, "legacy/off.ts"))).toContain("Parsing error");
  expect(fatalMessage(await diagsOf(d, "default.ts"))).toContain("Parsing error");
});

test("native source parsing accepts the decorator option in fused and caller-buffer paths", () => {
  const opts = { filename: "input.ts", rules: RULES };
  const parse = (options) => ez.parseSourceIntoBuffer(DECORATED_SRC, new ArrayBuffer(1024 * 1024), options).ast;
  const lintIntoBuffer = (options) => ez.parseAndLintSourceIntoBuffer(
    DECORATED_SRC, new ArrayBuffer(1024 * 1024), options,
  );
  for (const parseAndLint of [options => ez.parseAndLintSource(DECORATED_SRC, options), lintIntoBuffer]) {
    expect(parseAndLint(opts).ast.parseError).toBeTruthy();
    const { ast, diags } = parseAndLint({ ...opts, parserOptions: DECORATOR_OPTIONS });
    expect(ast.parseError).toBeFalsy();
    expect(diags.map(d => d.ruleName)).toEqual(["no-debugger"]);
  }
  expect(parse(opts).parseError).toBeTruthy();
  expect(parse({ ...opts, parserOptions: DECORATOR_OPTIONS }).parseError).toBeFalsy();
});

test("a custom parser: ez's parse errors are not fatal, rules still run, one warning", async () => {
  _resetCustomParserWarning();
  const d = project("custom-parser", `export default [{
  languageOptions: { parser: { meta: { name: "@babel/eslint-parser" }, parse() {} } },
}];\n`, { "a.js": "var c = ;\ndebugger;\n", "b.js": "debugger;\n" });
  const writes = [];
  const orig = process.stderr.write;
  process.stderr.write = function (chunk, ...rest) { writes.push(String(chunk)); return true; };
  let results;
  try {
    results = await lint([path.join(d, "a.js"), path.join(d, "b.js")], { cwd: d, rules: RULES, includeClean: true });
  } finally {
    process.stderr.write = orig;
  }
  for (const r of results) onlyDebugger(r.diagnostics);
  const warnings = writes.filter(w => w.includes("custom parsers are not supported"));
  expect(warnings.length).toBe(1);
  expect(warnings[0]).toContain("@babel/eslint-parser");
});

const EZ_CLI = path.resolve(__dirname, "../../bin/ez.js");
const RUNTIME = (typeof Bun !== "undefined" && Bun.which("node")) || process.execPath;
test("the Node CLI reads the decorator opt-in from flat config", () => {
  const d = project("decorators-cli", cfg([
    { rules: RULES },
    { files: ["**/legacy.ts"], languageOptions: { parserOptions: DECORATOR_OPTIONS } },
  ]), { "legacy.ts": DECORATED_SRC, "default.ts": DECORATED_SRC });
  const r = spawnSync(RUNTIME, [EZ_CLI, "lint", "--json", "legacy.ts", "default.ts"],
    { cwd: d, encoding: "utf8", timeout: 30_000 });
  expect(r.status).toBe(1);
  const byFile = Object.fromEntries(JSON.parse(r.stdout).map(({ file, diagnostics }) => [path.basename(file), diagnostics]));
  onlyDebugger(byFile["legacy.ts"]);
  expect(fatalMessage(byFile["default.ts"])).toContain("Parsing error");
});

const TS_PARSER = require.resolve("@typescript-eslint/parser", { paths: [path.resolve(__dirname, "../../js")] });

test("typescript-eslint's parser is not a custom parser: a broken .ts file is fatal and never fixed", async () => {
  // The shape of typescript-eslint's base config: the parser, no `files`.
  const d = project("ts-base", `import * as parser from ${JSON.stringify(TS_PARSER)};
export default [
  { name: "typescript-eslint/base", languageOptions: { parser, sourceType: "module" } },
  { rules: { "no-extra-semi": "error" } },
];\n`, { "broken.ts": "let a = 1;;\nlet c = ;\n", "good.js": "var b = 1;;\n" });
  const writes = [];
  const orig = process.stderr.write;
  _resetCustomParserWarning();
  process.stderr.write = function (chunk) { writes.push(String(chunk)); return true; };
  let results;
  try {
    results = await lint([path.join(d, "broken.ts"), path.join(d, "good.js")], { cwd: d, includeClean: true });
  } finally {
    process.stderr.write = orig;
  }
  expect(writes.filter(w => w.includes("custom parsers"))).toEqual([]);
  const byFile = Object.fromEntries(results.map(r => [path.basename(r.file), r.diagnostics]));
  expect(fatalMessage(byFile["broken.ts"])).toBe("Parsing error: Expected expression");
  expect(byFile["good.js"].map(x => x.ruleId)).toEqual(["no-extra-semi"]);

  const r = spawnSync(RUNTIME, [EZ_CLI, "lint", "--fix", "broken.ts", "good.js"], { cwd: d, encoding: "utf8" });
  expect(r.status).toBe(1);
  expect(r.stdout).toContain("Parsing error");
  expect(fs.readFileSync(path.join(d, "broken.ts"), "utf8")).toBe("let a = 1;;\nlet c = ;\n");
  expect(fs.readFileSync(path.join(d, "good.js"), "utf8")).toBe("var b = 1;\n");
});

test("a custom parser: a file ez can't parse is linted but not fixed; a good file is fixed", async () => {
  const d = project("custom-fix", `export default [{
  languageOptions: { parser: { meta: { name: "@babel/eslint-parser" }, parseForESLint() {} } },
  rules: { "no-extra-semi": "error" },
}];\n`, { "broken.js": "var a = 1;;\nvar c = ;\n", "good.js": "var b = 1;;\n" });
  const orig = process.stderr.write;
  process.stderr.write = function () { return true; };
  let out;
  try {
    out = await fix([path.join(d, "broken.js"), path.join(d, "good.js")], { cwd: d });
  } finally {
    process.stderr.write = orig;
  }
  expect(out.fixedFiles).toEqual([path.join(d, "good.js")]);
  expect(fs.readFileSync(path.join(d, "broken.js"), "utf8")).toBe("var a = 1;;\nvar c = ;\n");
  expect(fs.readFileSync(path.join(d, "good.js"), "utf8")).toBe("var b = 1;\n");
  // The broken file is still linted: its no-extra-semi report is kept, unfixed.
  const broken = out.results.find(r => r.file.endsWith("broken.js"));
  expect(broken.diagnostics.map(x => [x.ruleId, x.fatal, !!x.fix])).toEqual([["no-extra-semi", undefined, false]]);
});

test("the Bun CLI accepts built-in parsers without warning", () => {
  const rulesDir = path.resolve(__dirname, "../conformance/eslint/lib/rules");
  if (!fs.existsSync(rulesDir)) return;
  const cli = path.resolve(__dirname, "../../src/bun/lint.js");
  const espreePath = require.resolve("../../js/node_modules/espree");
  for (const parser of [espreePath, TS_PARSER]) {
    const d = project("ezlint-built-in-parser", `import * as parser from ${JSON.stringify(parser)};
export default [{ languageOptions: { parser }, rules: ${JSON.stringify(RULES)} }];`, { "a.js": "debugger;" });
    const result = spawnSync(process.execPath, [cli, "--workers=0", "a.js"], {
      cwd: d, encoding: "utf8", timeout: 30000,
    });
    expect(result.status).toBe(1);
    expect(result.stdout).toContain("no-debugger");
    expect(result.stderr).not.toContain("custom parsers are not supported");
  }
});

test("the Bun CLI applies the decorator opt-in with inline and worker linting", () => {
  const rulesDir = path.resolve(__dirname, "../conformance/eslint/lib/rules");
  if (!fs.existsSync(rulesDir)) return;
  const d = project("ezlint-decorators", cfg([
    { rules: RULES },
    { files: ["**/legacy.ts"], languageOptions: { parserOptions: DECORATOR_OPTIONS } },
  ]), { "legacy.ts": DECORATED_SRC, "default.ts": DECORATED_SRC });
  const cli = path.resolve(__dirname, "../../src/bun/lint.js");
  for (const workers of [0, 2]) {
    const run = file => spawnSync(process.execPath, [cli, `--workers=${workers}`, file],
      { cwd: d, encoding: "utf8", timeout: 30_000 });
    const on = run("legacy.ts");
    expect(on.status).toBe(1);
    expect(on.stdout).toContain("no-debugger");
    expect(on.stdout).not.toContain("Parsing error");
    const off = run("default.ts");
    expect(off.status).toBe(1);
    expect(off.stdout).toContain("Parsing error");
  }
}, 60_000);

test("the bun ezlint CLI reads languageOptions from its config", () => {
  // ezlint bundles ESLint's core rules from the eslint submodule, which CI
  // doesn't check out.
  const rulesDir = path.resolve(__dirname, "../conformance/eslint/lib/rules");
  if (typeof Bun === "undefined" || !fs.existsSync(rulesDir)) return;
  const d = project("ezlint", cfg([
    { rules: RULES, languageOptions: { sourceType: "commonjs", parserOptions: { ecmaFeatures: { jsx: true } } } },
  ]), { "a.js": RETURN_SRC, "App.js": "const App = () => <div>hi</div>;\ndebugger;\n" });
  const cli = path.resolve(__dirname, "../../src/bun/lint.js");
  for (const f of ["a.js", "App.js"]) {
    const r = spawnSync(process.execPath, [cli, "--workers=0", "--config", path.join(d, "eslint.config.mjs"), path.join(d, f)],
      { cwd: d, encoding: "utf8", timeout: 60000 });
    expect(r.stdout).not.toContain("Parsing error");
    expect(r.stdout).toContain("no-debugger");
  }
});

test("the bun ezlint CLI: -c matches files relative to cwd; workers warn about custom parsers once", () => {
  const rulesDir = path.resolve(__dirname, "../conformance/eslint/lib/rules");
  if (typeof Bun === "undefined" || !fs.existsSync(rulesDir)) return;
  const d = project("ezlint-c", `export default [
  { rules: ${JSON.stringify(RULES)} },
  { files: ["lib/**/*.js"], languageOptions: { sourceType: "commonjs" } },
  { files: ["script.js"], languageOptions: { sourceType: "script" } },
  { files: [(f) => /p[0-9]\.js$/.test(f)], languageOptions: { parser: { meta: { name: "@babel/eslint-parser" } } } },
];\n`, { "sub/lib/a.js": RETURN_SRC, "lib/a.js": RETURN_SRC, "p1.js": "var c = ;\ndebugger;\n", "p2.js": "debugger;\n",
    "script.js": RETURN_SRC, "module.mjs": RETURN_SRC });
  const cli = path.resolve(__dirname, "../../src/bun/lint.js");
  const run = (cwd, files, workers) => spawnSync(process.execPath,
    [cli, `--workers=${workers}`, "--config", path.join(d, "eslint.config.mjs"), ...files.map(f => path.join(d, f))],
    { cwd, encoding: "utf8", timeout: 60000 });
  const sub = path.join(d, "sub");
  expect(run(sub, ["sub/lib/a.js"], 0).stdout).not.toContain("Parsing error");
  expect(run(sub, ["lib/a.js"], 0).stdout).toContain("Parsing error");
  const returns = run(d, ["lib/a.js", "script.js", "module.mjs"], 2).stdout;
  expect(returns.match(/Parsing error: .*return/g)).toHaveLength(2);
  expect(returns).toContain("no-debugger");
  const r = run(d, ["p1.js", "p2.js"], 2);
  expect(r.stdout).not.toContain("Parsing error");
  expect(r.stderr.split("custom parsers are not supported").length - 1).toBe(1);
});
