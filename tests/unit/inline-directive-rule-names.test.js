"use strict";
const { test, expect } = require("bun:test");
const path = require("node:path");
const { createRequire } = require("node:module");
const { lintSourceNative } = require("../../js/index.js");
const fromJs = createRequire(path.resolve(__dirname, "../../js/package.json"));
const { Linter } = fromJs("eslint");
const parser = fromJs("@typescript-eslint/parser");
const plugin = fromJs("@typescript-eslint/eslint-plugin");

const linter = new Linter({ configType: "flat" });
const filename = "directives.ts";

function assertParity(rule, code, reported) {
  const expected = linter.verify(code, [{
    files: ["**/*.ts"],
    languageOptions: { parser },
    plugins: { "@typescript-eslint": plugin },
    linterOptions: { reportUnusedDisableDirectives: "off" },
  }], { filename });
  expect(expected.map(d => d.ruleId)).toEqual(reported);

  const actual = lintSourceNative(code, { filename, lang: "ts", rules: { [rule]: "warn" } })
    .filter(d => d.ruleName === rule);
  expect(actual.map(d => [d.line, d.col + 1, d.severity]))
    .toEqual(expected.map(d => [d.line, d.column, d.severity]));
}

test("no-shadow directives distinguish the core and TypeScript rule names", () => {
  const core = "no-shadow";
  const ts = "@typescript-eslint/no-shadow";
  const shadow = "const x = 1; { const x = 2; }";
  for (const [on, off] of [[ts, core], [core, ts]]) {
    for (const settings of [`${off}: off, ${on}: error`, `${on}: error, ${off}: off`]) {
      const config = `/* eslint ${settings} */`;
      assertParity(core, `${config}\n${shadow}`, [on]);
      assertParity(core, `${config}\n// eslint-disable-next-line ${off}\n${shadow}`, [on]);
      assertParity(core, `${config}\n${shadow} // eslint-disable-line ${on}`, []);
      assertParity(core, [
        config, `/* eslint-disable ${on} */`, `/* eslint-enable ${off} */`, shadow,
        `/* eslint-enable ${on} */`, shadow.replaceAll("x", "y"),
      ].join("\n"), [on]);
    }
  }
});

test("default-param-last uses the same directive name mapping", () => {
  const core = "default-param-last";
  const ts = "@typescript-eslint/default-param-last";
  const code = "function f(a = 1, b: number) {}";
  assertParity(core, `/* eslint ${core}: off */\n/* eslint ${ts}: error */\n${code}`, [ts]);
  assertParity(core, `/* eslint ${core}: error */\n${code}`, [core]);
  assertParity(core, `/* eslint ${ts}: error */\n${code}`, [ts]);
  assertParity(core, `/* eslint ${ts}: off */\n${code}`, []);
});

test("disabling an enabled alias leaves the other enabled alias reporting", () => {
  const core = "no-shadow";
  const ts = "@typescript-eslint/no-shadow";
  const config = `/* eslint ${core}: warn, ${ts}: error */`;
  const code = "const x = 1; { const x = 2; }";
  assertParity(core, `${config}\n/* eslint-disable ${core} */\n${code}`, [ts]);
  assertParity(core, `${config}\n/* eslint-disable ${ts} */\n${code}`, [core]);
  assertParity(core, `${config}\n/* eslint-disable */\n${code}`, []);
});
