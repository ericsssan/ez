// src/linter/upstream_rules.zig decides whether a config names a real rule or a
// typo, so every rule of the installed ESLint and of the plugins it lists must be
// in it.
const { test, expect } = require("bun:test");
const fs = require("fs");
const path = require("path");
const { createRequire } = require("module");

const root = path.join(__dirname, "../..");
const load = createRequire(path.join(root, "js/package.json"));
const source = fs.readFileSync(path.join(root, "src/linter/upstream_rules.zig"), "utf8");

function listed(set) {
  const body = source.split(`pub const ${set} =`)[1].split("});")[0];
  return new Set([...body.matchAll(/\.\{"([^"]+)"\}/g)].map(match => match[1]));
}

test("lists every ESLint rule", () => {
  const names = listed("eslint");
  const installed = [...load("eslint/use-at-your-own-risk").builtinRules.keys()];
  expect(installed.filter(name => !names.has(name))).toEqual([]);
});

test("lists every typescript-eslint rule", () => {
  const names = listed("typescript");
  const installed = Object.keys(load("@typescript-eslint/eslint-plugin").rules);
  expect(installed.filter(name => !names.has(name))).toEqual([]);
});

for (const plugin of ["unicorn", "promise"]) {
  test(`lists every ${plugin} rule`, () => {
    const names = listed(plugin);
    const loaded = load(`eslint-plugin-${plugin}`);
    const installed = Object.keys((loaded.default ?? loaded).rules);
    expect(installed.length).toBeGreaterThan(0);
    expect(installed.filter(name => !names.has(name))).toEqual([]);
  });
}
