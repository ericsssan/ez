"use strict";

const { test, expect } = require("bun:test");
const fs = require("node:fs");
const { createRequire } = require("node:module");
const os = require("node:os");
const path = require("node:path");
const { lint, lintSource } = require("../../js/api");
const { parseSource, getTagNames } = require("../../js/index");
const { runPlugins } = require("../../js/eslint-runner");
const { loadCoreRules, loadPlugin } = require("../../js/load-plugin");
const requireFromJS = createRequire(require.resolve("../../js/api"));
const { builtinRules } = requireFromJS("eslint/use-at-your-own-risk");

const codePathRules = [
  "array-callback-return", "complexity", "consistent-return", "constructor-super",
  "getter-return", "no-constructor-return", "no-fallthrough", "no-invalid-this",
  "no-promise-executor-return", "no-this-before-super", "no-unreachable-loop",
  "no-unreachable", "no-useless-assignment", "no-useless-return", "require-atomic-updates",
];

async function checkFileOrders(fixtures, ruleNames, verify, plugins) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-code-paths-"));
  const config = () => ({
    includeClean: true,
    rules: Object.fromEntries(ruleNames.map(rule => [rule, "error"])),
    plugins,
  });
  try {
    for (const reversed of [false, true]) {
      // lint() sorts paths, so reverse the filename prefixes to reverse traversal.
      const files = fixtures.map(([name, text], i) => {
        const file = path.join(dir, `${reversed ? fixtures.length - 1 - i : i}-${name}`);
        fs.writeFileSync(file, text);
        return { file, text };
      });
      const expected = [];
      for (const { file } of files) {
        expected.push((await lint([file], config()))[0]);
      }
      verify(expected.map(result => result.diagnostics));
      const byFile = (a, b) => a.file < b.file ? -1 : a.file > b.file ? 1 : 0;
      const ordered = files.slice().sort(byFile);
      expect(await lint(ordered.map(f => f.file), config())).toEqual(expected.slice().sort(byFile));

      const sourceConfig = config();
      for (const { file, text } of ordered) {
        sourceConfig.filename = file;
        expect(await lintSource(text, sourceConfig)).toEqual(expected.find(f => f.file === file).diagnostics);
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
}

function checkCodePathRules(prefix, plugins) {
  return checkFileOrders([
    ["a.js", "foo();\n"],
    ["b.js", "foo();\nbar();\n"],
    ["empty.js", ""],
    ["malformed.js", "const = ;"],
    ["common.cjs", "module.exports = function f() { return 1; foo(); };"],
    ["module.mjs", "export function f(x) { if (x) return 1; }"],
  ], codePathRules.map(rule => prefix + rule), ([a, b, empty, malformed, common, module]) => {
    expect(a).toEqual([]);
    expect(b).toEqual([]);
    expect(empty).toEqual([]);
    expect(malformed).toHaveLength(1);
    expect(malformed[0].fatal).toBe(true);
    expect(common.map(d => d.ruleId)).toContain(prefix + "no-unreachable");
    expect(module.map(d => d.ruleId)).toContain(prefix + "consistent-return");
  }, plugins);
}

test("code-path rules agree between batch, single-file and source linting", async () => {
  await checkCodePathRules("");
});

test("the JavaScript versions of all bundled code-path rules agree too", async () => {
  // An alias routes rules with native implementations through the JS runner too.
  const rules = Object.fromEntries(codePathRules.map(rule => [rule, builtinRules.get(rule)]));
  await checkCodePathRules("core/", [{ prefix: "core", plugin: { rules } }]);
});

test("a throwing code-path rule leaves later files unaffected", async () => {
  const rules = {
    throwing: {
      create(context) {
        let functions = 0;
        return {
          onCodePathStart(codePath) {
            if (codePath.origin !== "function") return;
            functions++;
            if (context.sourceCode.text.startsWith("boom")) throw new Error("callback failed");
          },
          "Program:exit"(node) { context.report({ node, message: `${functions} functions` }); },
        };
      },
    },
  };
  await checkFileOrders([
    ["a.js", "boom; function f() {}\n"],
    ["b.js", "function f(a) { let x = 1; x = 2; return a; }\n"],
    ["c.mjs", "export function g() { return () => 1; }\n"],
  ], ["test/throwing", "consistent-return", "no-useless-return"], groups => {
    expect(groups.map(diagnostics => diagnostics.map(d => d.message).sort())).toEqual([
      ["1 functions", "Plugin error: callback failed"],
      ["1 functions"],
      ["2 functions"],
    ]);
  }, [{ prefix: "test", plugin: { rules } }]);
});

test("synthetic body selector slots stay aligned with following rules", async () => {
  const rules = {
    body: {
      create(context) {
        const filename = path.basename(context.filename);
        return {
          ":matches(ClassBody, TSInterfaceBody, TSTypeLiteral):exit"(node) {
            context.report({ node, message: `${node.type} in ${filename}` });
          },
        };
      },
    },
    identifier: {
      create(context) {
        return { Identifier(node) { context.report({ node, message: node.name }); } };
      },
    },
  };
  await checkFileOrders([
    ["a.ts", "interface A { first: number }"],
    ["b.ts", "type B = { second: number };"],
    ["c.ts", "class C { third = 1; }"],
  ], ["test/body", "test/identifier"], groups => {
    for (const diagnostics of groups) {
      expect(diagnostics.map(d => d.ruleId)).toContain("test/body");
      expect(diagnostics.map(d => d.ruleId)).toContain("test/identifier");
    }
  }, [{ prefix: "test", plugin: { rules } }]);
});

test("real plugin selector slots stay aligned before the bundled core rules", () => {
  const related = "@typescript-eslint/related-getter-setter-pairs";
  const [typescriptRule] = loadPlugin("@typescript-eslint/eslint-plugin", {
    only: new Set(["related-getter-setter-pairs"]),
  });
  typescriptRule.meta.name = related;
  const plugins = [
    typescriptRule,
    ...loadPlugin("eslint-plugin-unicorn", { only: new Set(["no-array-for-each", "no-new-array"]) }),
    ...loadCoreRules(),
  ];
  const fixtures = ["a", "b", "c"].map(name => ({
    filename: `${name}.ts`,
    source: `interface ${name.toUpperCase()} { get value(): string; set value(value: number); }
      new Array(2).forEach(item => { console.log(item); });`,
  }));
  const lintFile = ({ filename, source }, rules) => {
    const ast = parseSource(source, { filename, sourceType: "module" });
    return runPlugins(ast, rules, { filename, sourceType: "module", tagNames: getTagNames() })
      .map(({ ruleId, message, loc }) => ({ ruleId, message, loc }));
  };
  const expected = fixtures.map(file => lintFile(file, [...plugins]));
  for (const diagnostics of expected) {
    const ids = diagnostics.map(d => d.ruleId);
    expect(ids).toContain(related);
    expect(ids).toContain("eslint-plugin-unicorn/no-array-for-each");
    expect(ids).toContain("eslint-plugin-unicorn/no-new-array");
  }
  expect(fixtures.map(file => lintFile(file, plugins))).toEqual(expected);
});

for (const twoVisitors of [false, true]) {
  test(`ordinary rule state stays file-local with ${twoVisitors ? "two visitors" : "one visitor"}`, async () => {
    const fixtures = [["a.js", "a; b;"], ["b.js", "longer;"], ["c.js", "c; d; e;"]];
    const rules = {
      state: {
        create(context) {
          const filename = path.basename(context.filename);
          const length = context.sourceCode.text.length;
          let count = 0;
          function report(node) {
            context.report({ node, message: `${filename} ${length} ${++count}` });
          }
          return twoVisitors ? { Identifier: report, "Program:exit": report } : { Identifier: report };
        },
      },
    };
    await checkFileOrders(fixtures, ["test/state"], groups => {
      for (const [i, diagnostics] of groups.entries()) {
        const [filename, source] = fixtures[i];
        const total = [2, 1, 3][i] + Number(twoVisitors);
        expect(diagnostics.map(d => d.message.replace(/^\d+-/, "")).sort()).toEqual(
          Array.from({ length: total }, (_, count) => `${filename} ${source.length} ${count + 1}`),
        );
      }
    }, [{ prefix: "test", plugin: { rules } }]);
  });
}
