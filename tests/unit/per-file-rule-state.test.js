"use strict";
// What a rule does for one file must not change what it reports on another.
const { test, expect } = require("bun:test");
const fs = require("node:fs");
const { createRequire } = require("node:module");
const os = require("node:os");
const path = require("node:path");
const { lint, lintSource } = require("../../js/api");
const { runPlugins } = require("../../js/eslint-runner");
const { parseSource, getTagNames } = require("../../js/index");
const requireFromJS = createRequire(require.resolve("../../js/api"));

function permutations(items) {
  if (items.length < 2) return [items];
  return items.flatMap((item, i) =>
    permutations(items.toSpliced(i, 1)).map(rest => [item, ...rest]));
}

function customPlugin(creates) {
  const rules = Object.fromEntries(Object.entries(creates).map(([name, create]) => [name, { create }]));
  return { prefix: "test", plugin: { rules } };
}

/**
 * Lint `fixtures` ([name, source, expected messages]) in every order, through
 * lint() and through lintSource() with one config object, and compare each
 * file with linting it alone.
 */
async function checkEveryOrder(plugin, ruleNames, fixtures) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-rule-state-"));
  const config = () => ({
    noConfigLookup: true,
    includeClean: true,
    plugins: [plugin],
    rules: Object.fromEntries(ruleNames.map(name => [`${plugin.prefix}/${name}`, "error"])),
  });
  try {
    for (const order of permutations(fixtures)) {
      // lint() sorts its paths, so the prefix sets the order.
      const files = order.map(([name, source], i) => {
        const file = path.join(dir, `${i}-${name}`);
        fs.writeFileSync(file, source);
        return file;
      });
      const alone = [];
      for (const file of files) alone.push(...await lint([file], config()));
      expect(alone.map(r => r.diagnostics.map(d => d.message))).toEqual(order.map(f => f[2]));

      expect(await lint(files, config())).toEqual(alone);

      const shared = config();
      for (const [i, file] of files.entries()) {
        shared.filename = file;
        expect(await lintSource(order[i][1], shared)).toEqual(alone[i].diagnostics);
      }
    }
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
}

async function lintMessages(plugin, rule, filename, source) {
  const diagnostics = await lintSource(source, {
    noConfigLookup: true, plugins: [plugin], filename, rules: { [`${plugin.prefix}/${rule}`]: "error" },
  });
  return diagnostics.map(d => d.message);
}

const reportNames = context => ({
  Identifier(node) { context.report({ node, message: node.name }); },
});

const createCases = {
  "throws in create()": () => { throw new Error("create failed"); },
  "returns {} from create()": () => ({}),
  "returns nothing from create()": () => undefined,
};
for (const [title, createForSkipped] of Object.entries(createCases)) {
  test(`a rule that ${title} for one file still runs on the others`, async () => {
    const plugin = customPlugin({
      other: context => ({
        Identifier(node) { context.report({ node, message: `other ${node.name}` }); },
      }),
      sometimes: context =>
        context.filename.endsWith("skip.js") ? createForSkipped() : reportNames(context),
    });
    await checkEveryOrder(plugin, ["other", "sometimes"], [
      ["a.js", "a();", ["other a", "a"]],
      ["skip.js", "skip();", ["other skip"]],
      ["b.js", "b();", ["other b", "b"]],
    ]);
  });
}

test("a rule whose visitors change with the file sees the right ones", async () => {
  const plugin = customPlugin({
    shape: context => {
      if (context.filename.endsWith("none.js")) return {};
      if (context.filename.endsWith("names.js")) return reportNames(context);
      return {
        "CallExpression > Identifier"(node) { context.report({ node, message: `callee ${node.name}` }); },
        "Program:exit"(node) { context.report({ node, message: "end" }); },
      };
    },
  });
  await checkEveryOrder(plugin, ["shape"], [
    ["none.js", "a();", []],
    ["names.js", "b();", ["b"]],
    ["calls.js", "c(); d;", ["callee c", "end"]],
  ]);
});

test("reports made inside create() appear once for every file", async () => {
  const plugin = customPlugin({
    // Reports from create() and returns no visitors, as the React Compiler rules do.
    direct: context => {
      context.report({ node: context.sourceCode.ast, message: `direct ${context.sourceCode.text}` });
      return {};
    },
    // Changes shape, so the runner starts over part of the way through the rules.
    shape: context => context.filename.endsWith("names.js") ? reportNames(context) : { Program() {} },
  });
  await checkEveryOrder(plugin, ["direct", "shape"], [
    ["a.js", "a;", ["direct a;"]],
    ["names.js", "b;", ["direct b;", "b"]],
    ["c.js", "c;", ["direct c;"]],
  ]);
});

test("React Compiler rules report on every file", async () => {
  const plugin = { prefix: "react-hooks", plugin: requireFromJS("eslint-plugin-react-hooks") };
  const source = name => `function ${name}({ on }) { const ref = useRef(null); ref.current = on; return <div />; }`;
  // The message quotes the source line, so read it from single-file runs.
  const [a, c] = [await lintMessages(plugin, "refs", "a.jsx", source("A")), await lintMessages(plugin, "refs", "c.jsx", source("C"))];
  expect([a.length, c.length]).toEqual([1, 1]);
  await checkEveryOrder(plugin, ["refs"], [
    ["a.jsx", source("A"), a],
    ["b.jsx", "b();", []],
    ["c.jsx", source("C"), c],
  ]);
});

test("a rule that throws in a callback leaves later files unaffected", async () => {
  const plugin = customPlugin({
    throwing: context => {
      let seen = 0;
      return {
        Identifier(node) {
          seen++;
          if (node.name === "boom") throw new Error("callback failed");
        },
        "Program:exit"(node) { context.report({ node, message: `saw ${seen}` }); },
      };
    },
    names: reportNames,
  });
  await checkEveryOrder(plugin, ["throwing", "names"], [
    ["a.js", "a;", ["a", "saw 1"]],
    ["throwing.js", "boom;", ["Plugin error: callback failed", "boom", "saw 1"]],
    ["b.js", "b; c;", ["b", "saw 2", "c"]],
  ]);
});

const typescriptPlugin = {
  prefix: "@typescript-eslint",
  plugin: requireFromJS("@typescript-eslint/eslint-plugin"),
};

test("no-useless-empty-export reports .ts files linted after .d.ts files", async () => {
  const message = "Empty export does nothing and can be removed.";
  await checkEveryOrder(typescriptPlugin, ["no-useless-empty-export"], [
    ["a.d.ts", "export declare const a: number;\nexport {};", []],
    ["b.ts", "export const b = 1;\nexport {};", [message]],
    ["c.ts", "import 'c';\nexport {};", [message]],
  ]);
});

test("naming-convention reports files linted after one it cannot handle", async () => {
  const message = name => `Variable name \`${name}\` must match one of the following formats: camelCase, UPPER_CASE`;
  await checkEveryOrder(typescriptPlugin, ["naming-convention"], [
    // create() throws on a for-of declaration.
    ["throws.ts", "for (const item of items) use(item);", []],
    ["a.ts", "const snake_a = 1;", [message("snake_a")]],
    ["b.ts", "const snake_b = 1;", [message("snake_b")]],
  ]);
});

// ── Parent checks in callbacks (#100) ───────────────────────────

const guards = {
  "call.js": report => function (node) {
    if (node.parent.type !== "CallExpression") return;
    report(node);
  },
  "init.js": report => function (node) {
    if (node.parent.type !== "VariableDeclarator") return;
    report(node);
  },
  "plain.js": report => function (node) { report(node); },
};
function guardedNames(context) {
  const name = Object.keys(guards).find(key => context.filename.endsWith(key));
  return { Identifier: guards[name](node => context.report({ node, message: node.name })) };
}

test("a parent check in one file's callback is not applied to another file", async () => {
  // One rule is dispatched on its own, two share a list, and the repeats have equal checks.
  for (const creates of [
    { one: guardedNames },
    { one: guardedNames, two: () => ({ Identifier() {} }) },
    { one: guardedNames, two: guardedNames, three: () => ({ Identifier() {} }) },
  ]) {
    const repeat = Object.values(creates).filter(create => create === guardedNames).length;
    const names = (...list) => list.flatMap(name => Array(repeat).fill(name));
    const source = "let a = b; c(d);";
    await checkEveryOrder(customPlugin(creates), Object.keys(creates), [
      ["call.js", source, names("c", "d")],
      ["init.js", source, names("a", "b")],
      ["plain.js", source, names("a", "b", "c", "d")],
    ]);
  }
});

test("callbacks with one source text can check for different parents", async () => {
  const plugin = customPlugin({
    closure: context => {
      const parentType = context.filename.endsWith("call.js") ? "CallExpression" : "VariableDeclarator";
      return {
        Identifier(node) {
          if (node.parent.type !== parentType) return;
          context.report({ node, message: node.name });
        },
      };
    },
    other: () => ({ Identifier() {} }),
  });
  const source = "let a = b; c(d);";
  await checkEveryOrder(plugin, ["closure", "other"], [
    ["call.js", source, ["c", "d"]],
    ["init.js", source, ["a", "b"]],
  ]);
});

test("a callback checking for an unlisted parent is not dropped", async () => {
  // Handlers for these types used to be removed when the checked parent was
  // missing from a fixed list. `if` was missing for `break`.
  const plugin = customPlugin({
    breaks: context => ({
      BreakStatement: context.filename.endsWith("if.js")
        ? function (node) {
          if (node.parent.type !== "IfStatement") return;
          context.report({ node, message: "break in if" });
        }
        : function (node) { context.report({ node, message: "break" }); },
    }),
    other: () => ({ BreakStatement() {} }),
  });
  await checkEveryOrder(plugin, ["breaks", "other"], [
    ["if.js", "while (a) { if (b) break; }", ["break in if"]],
    ["plain.js", "while (a) { break; }", ["break"]],
  ]);
});

test("a parent check later in a callback does not hide earlier reports", async () => {
  const plugin = customPlugin({
    late: context => ({
      Identifier(node) {
        context.report({ node, message: node.name });
        if (node.parent.type !== "CallExpression") return;
        context.report({ node, message: `call ${node.name}` });
      },
    }),
    other: () => ({ Identifier() {} }),
  });
  await checkEveryOrder(plugin, ["late", "other"], [
    ["a.js", "a;", ["a"]],
    ["b.js", "b();", ["b", "call b"]],
  ]);
});

test("languageOptions from one file do not stay for the next", () => {
  const seen = [];
  const plugins = [{
    meta: { name: "test/options" },
    create({ languageOptions: { sourceType, ecmaVersion } }) {
      seen.push([sourceType, ecmaVersion]);
      return {};
    },
  }];
  for (const languageOptions of [undefined, { sourceType: "script", ecmaVersion: 2015 }, undefined]) {
    runPlugins(parseSource("a;", { filename: "a.js" }), plugins, { filename: "a.js", tagNames: getTagNames(), languageOptions });
  }
  expect(seen).toEqual([["module", 2022], ["script", 2015], ["module", 2022]]);
});

// ── Handlers shared between files ───────────────────────────────

// The runner reads .ez/rules from the working directory once per process.
function runWithRuleCache(rules, script) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-rule-cache-"));
  try {
    fs.mkdirSync(path.join(dir, ".ez", "rules"), { recursive: true });
    fs.writeFileSync(path.join(dir, ".ez", "rules", "test.json"), JSON.stringify({ plugin: "test", analyzerVersion: 1, rules }));
    const file = path.join(dir, "run.cjs");
    fs.writeFileSync(file, `
      const { parseSource, getTagNames } = require(${JSON.stringify(require.resolve("../../js/index"))});
      const { runPlugins } = require(${JSON.stringify(require.resolve("../../js/eslint-runner"))});
      const tagNames = getTagNames();
      const run = (plugins, filename, ruleConfig, options) =>
        runPlugins(parseSource(filename.split(".")[0] + "();", { filename }), plugins, { filename, tagNames, ruleConfig, ...options })
          .map(r => r.message);
      const orders = items => items.length < 2 ? [items]
        : items.flatMap((item, i) => orders(items.toSpliced(i, 1)).map(rest => [item, ...rest]));
      ${script}
    `);
    const result = Bun.spawnSync([process.execPath, file], { cwd: dir, env: { ...process.env, EZ_DISABLE_TIER_A: "", EZ_DISABLE_RULE_METADATA: "" } });
    expect(result.stderr.toString()).toBe("");
    return JSON.parse(result.stdout.toString());
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
}

test("shared handlers are created once and report on every file", () => {
  for (const strategy of ["shared-handlers", "shared-handlers-via-rewrite"]) {
    const { creates, runs } = runWithRuleCache({ shared: { strategy } }, `
      let creates = 0;
      const report = context => node => context.report({ node, message: context.filename + " " + node.name + " " + context.options[0] });
      const plugins = [
        { meta: { name: "test/shared" }, create(context) {
          creates++;
          return { Identifier: report(context), "CallExpression > Identifier": report(context) };
        } },
        { meta: { name: "test/fresh" }, create: context => ({ Identifier: report(context), "CallExpression > Identifier": report(context) }) },
      ];
      const one = { "test/shared": ["x"], "test/fresh": ["x"] }, two = { "test/shared": ["y"], "test/fresh": ["y"] };
      const runs = [["a.js", one], ["b.js", one], ["c.js", one], ["d.js", two], ["e.js", two]]
        .map(([name, config]) => run(plugins, name, config));
      console.log(JSON.stringify({ creates, runs }));
    `);
    expect(creates).toBe(2);
    expect(runs).toEqual(["a x", "b x", "c x", "d y", "e y"].map(text => {
      const [name, option] = text.split(" ");
      return Array(4).fill(`${name}.js ${name} ${option}`);
    }));
  }
});

test("a rule marked as shared still runs after a file it throws or returns nothing on", () => {
  const failures = runWithRuleCache({ shared: { strategy: "shared-handlers" } }, `
    const failures = [];
    for (const skip of [() => { throw new Error("no"); }, () => ({})]) {
      for (const order of orders(["a.js", "skip.js", "b.js"])) {
        const plugins = [{ meta: { name: "test/shared" }, create: context => context.filename === "skip.js"
          ? skip() : { Identifier(node) { context.report({ node, message: context.filename }); } } }];
        // The second config also reaches a skipped file through a config change.
        for (const configs of [[{}, null, null], [{}, {}, null]]) {
          let config;
          const got = order.map((name, i) => run(plugins, name, config = configs[i] ?? config));
          // Once handlers are shared, create() is not called for skip.js.
          order.forEach((name, i) => {
            if (name !== "skip.js" && got[i].join() !== name) failures.push([order, name, got[i]]);
          });
        }
      }
    }
    console.log(JSON.stringify(failures));
  `);
  expect(failures).toEqual([]);
});

test("handlers are not shared when create() reads a value that differs between files", () => {
  const read = prop => ({ strategy: "shared-handlers", createReads: [{ prop, kind: "property-read", cls: "static" }] });
  const { filename, settings } = runWithRuleCache({
    filename: read("physicalFilename"), settings: read("settings"),
  }, `
    const rule = (name, prop) => [{ meta: { name: "test/" + name }, create(context) {
      const value = JSON.stringify(context[prop]);
      return { Identifier(node) { context.report({ node, message: value }); } };
    } }];
    const config = {};
    const byName = rule("filename", "physicalFilename"), bySettings = rule("settings", "settings");
    console.log(JSON.stringify({
      filename: ["a.js", "b.js"].map(name => run(byName, name, config)),
      settings: [1, 2].map(x => run(bySettings, "a.js", config, { settings: { x } })),
    }));
  `);
  expect(filename).toEqual([['"a.js"'], ['"b.js"']]);
  expect(settings).toEqual([['{"x":1}'], ['{"x":2}']]);
});
