// The files lint() takes from a directory, against ESLint's own list.
import { test, expect, beforeAll, afterAll } from "bun:test";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, realpathSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import path from "node:path";

const require = createRequire(import.meta.url);
const { lint } = require("../../js/api.js");
const { ESLint } = createRequire(require.resolve("../../js/api.js"))("eslint");

const FILES = [
  "a.js", "b.gen.js", "types/t.d.ts", ".yarn/releases/y.cjs", ".next/server/c.js", "dist/d.js", "dist/keep/k.js",
  "pkg/dist/e.js", "pkg/src/f.ts", "src/dist.js", "src/[id]/p.tsx", "node_modules/m/i.js", ".git/h.js",
];
let root;
let count = 0;
const cwd = process.cwd();

beforeAll(() => {
  root = realpathSync(mkdtempSync(path.join(tmpdir(), "ez-ignores-")));
  for (const file of FILES) {
    mkdirSync(path.join(root, path.dirname(file)), { recursive: true });
    writeFileSync(path.join(root, file), "debugger;\n");
  }
});
afterAll(() => {
  process.chdir(cwd);
  rmSync(root, { recursive: true, force: true });
});

/** [file, ignored] for both, with the config in the project. */
async function lists(entries, targets, from = ".") {
  const files = { files: ["**/*.{js,mjs,cjs,jsx,ts,mts,cts,tsx}"] };
  const configs = [...entries, files, { rules: { "no-debugger": "error" } }];
  const name = `../${path.basename(root)}-${count++}.config.cjs`;
  const configFile = path.join(root, name);
  globalThis.__ezIgnoresConfig = configs;
  writeFileSync(configFile, "module.exports = globalThis.__ezIgnoresConfig;");
  const shape = (results, file, messages) => results
    .map(r => [path.relative(root, path.resolve(r[file])), r[messages].some(m => m.message.startsWith("File ignored"))]).sort();
  try {
    process.chdir(path.join(root, from));
    const eslint = new ESLint({ cwd: process.cwd(), overrideConfigFile: true, overrideConfig: configs, errorOnUnmatchedPattern: false });
    return {
      ez: shape(await lint(targets, { configFile }), "file", "diagnostics"),
      eslint: shape(await eslint.lintFiles(targets), "filePath", "messages"),
    };
  } finally {
    rmSync(configFile);
  }
}

const CASES = {
  "no ignores": [],
  "everything below": [{ ignores: ["dist/**"] }],
  "a directory": [{ ignores: ["dist/"] }],
  "a name without a slash": [{ ignores: ["dist"] }],
  "a directory anywhere": [{ ignores: ["**/dist/"] }],
  "hidden directories and declarations": [{ ignores: [".yarn/**", ".next/", "**/*.d.ts"] }],
  "all hidden": [{ ignores: ["**/.*/**"] }],
  "a leading ./": [{ ignores: ["./dist/**", "!./dist/keep/**"] }],
  "! below an ignored directory has no effect": [{ ignores: ["dist/", "!dist/keep/k.js"] }],
  "! below ignored contents": [{ ignores: ["dist/**/*", "!dist/keep/", "!dist/keep/**"] }],
  "! on a file": [{ ignores: ["**/*.js", "!a.js"] }],
  "! in a later entry": [{ ignores: ["**/dist/"] }, { ignores: ["!pkg/dist/"] }],
  "! before the pattern": [{ ignores: ["!a.js", "**/*.js"] }],
  "!! turns the meaning twice": [{ ignores: ["dist/**", "!!a.js"] }],
  "!! before a group": [{ ignores: ["pkg/**", "!!(*.ts)"] }],
  "./ before !": [{ ignores: ["./!(dist)"] }, { ignores: ["**/*.js", "./!a.js"] }],
  "only the first ./ is removed": [{ ignores: ["././a.js", "**/*.ts", "./!./types/t.d.ts"] }],
  "a named entry": [{ name: "global", ignores: ["pkg/"] }],
  "an entry with more keys is not global": [{ ignores: ["pkg/**"], rules: {} }],
  "a base path": [{ basePath: "pkg", ignores: ["dist/", "a.js"] }],
  "a function": [{ ignores: [file => file.endsWith("f.ts")] }],
  "braces and an escape": [{ ignores: ["{dist,types}/**", "src/\\[id\\]/**"] }],
  "everything": [{ ignores: ["**"] }],
  "an empty list": [{ ignores: [] }],
};
for (const [name, entries] of Object.entries(CASES)) {
  test(`global ignores: ${name}`, async () => {
    const all = await lists(entries, ["."]);
    expect(all.ez).toEqual(all.eslint);
    const named = await lists(entries, ["dist/keep/k.js", "a.js", "types/t.d.ts"]);
    expect(named.ez).toEqual(named.eslint);
  });
}

test("global ignores that are not a list of patterns fail the run", async () => {
  for (const ignores of ["dist", [1]]) {
    writeFileSync(path.join(root, "bad.cjs"), `module.exports = [{ ignores: ${JSON.stringify(ignores)} }];`);
    await expect(lint([root], { configFile: path.join(root, "bad.cjs") })).rejects.toThrow("Invalid config ignores");
    rmSync(path.join(root, "bad.cjs"));
  }
});

test("an ignores function that throws fails the run with the cause", async () => {
  const configFile = path.join(root, "throws.cjs");
  writeFileSync(configFile, "module.exports = [{ ignores: [file => file.no.such] }];");
  await expect(lint([path.join(root, "a.js")], { configFile, cwd: root })).rejects.toThrow(/failed for '.*a\.js': .*(such|undefined)/);
  rmSync(configFile);
});

test("naming an ignored directory fails with its path", async () => {
  const target = path.join(root, "node_modules");
  await expect(lint([target], {})).rejects.toThrow(`all files in '${target}' are ignored`);
});
