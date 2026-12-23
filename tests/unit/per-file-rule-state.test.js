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
  "calls context.on() and then throws in create()": context => {
    context.on("Identifier", node => context.report({ node, message: `listener ${node.name}` }));
    throw new Error("create failed");
  },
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
        context.filename.endsWith("skip.js") ? createForSkipped(context) : reportNames(context),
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

test("a callback that throws only once is reported whether or not it shares a node type", async () => {
  const plugin = customPlugin({
    once: context => {
      let thrown = false;
      return {
        Identifier(node) {
          context.report({ node, message: `before ${node.name}` });
          if (thrown) return;
          thrown = true;
          throw new Error("first call");
        },
      };
    },
    // Linted after b.js, a.js still has this rule's silenced handler next to the one above.
    sometimes: context => context.filename.endsWith("b.js") ? reportNames(context) : {},
  });
  await checkEveryOrder(plugin, ["once", "sometimes"], [
    ["a.js", "a;", ["Plugin error: first call", "before a"]],
    ["b.js", "b;", ["Plugin error: first call", "before b", "b"]],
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

// ── Rebuilding part of the way through the rules ────────────────

test("no-redeclare reports a .ts file linted after a .d.ts file", async () => {
  // no-useless-empty-export has no visitors for a.d.ts, so b.ts needs new
  // recipes after no-redeclare has already read its scopes.
  const { builtinRules } = requireFromJS("eslint/use-at-your-own-risk");
  const plugin = {
    prefix: "mixed",
    plugin: {
      rules: {
        "logical-assignment-operators": builtinRules.get("logical-assignment-operators"),
        "no-redeclare": builtinRules.get("no-redeclare"),
        "no-useless-empty-export": typescriptPlugin.plugin.rules["no-useless-empty-export"],
      },
    },
  };
  await checkEveryOrder(plugin, Object.keys(plugin.plugin.rules), [
    ["a.d.ts", "export declare const q: number;", []],
    ["b.ts", "var a = 1;\nvar a = 2;\nexport {};", ["'a' is already defined."]],
  ]);
});

test("scopes and parents read in create() belong to the Program that is visited", async () => {
  const plugin = customPlugin({
    // Keeps what it read, and needs it to match what the callbacks see.
    scopes: context => {
      const { sourceCode } = context;
      const [scope] = sourceCode.scopeManager.scopes;
      const { parent } = sourceCode.ast.body[0];
      sourceCode.getDeclaredVariables(sourceCode.ast.body[0]);
      return {
        Program(node) {
          if (scope.block === node) context.report({ node, message: "scope" });
          if (sourceCode.getScope(node).block === node) context.report({ node, message: "getScope" });
          if (parent === node && node.body[0].parent === node) context.report({ node, message: "parent" });
          const [variable] = sourceCode.getDeclaredVariables(node.body[0]);
          if (variable.defs[0].node.parent === node.body[0]) context.report({ node, message: "definition" });
          const chain = node.body[0].declarations[0].init;
          if (chain.expression.parent.parent.parent === node.body[0]) context.report({ node, message: "chain" });
        },
      };
    },
    // Changes shape, so the runner starts over after the rule above.
    shape: context => context.filename.endsWith("names.js")
      ? { Identifier() {} } : { "Program:exit"() {}, Literal() {} },
  });
  const messages = ["scope", "getScope", "parent", "definition", "chain"];
  await checkEveryOrder(plugin, ["scopes", "shape"], [
    ["a.js", "let a = x?.y;", messages],
    ["names.js", "let b = x?.y;", messages],
    ["c.js", "let c = x?.y;", messages],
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

// These tests start new processes, which can take over 5 s on a slow machine.
const SUBPROCESS_TIMEOUT = 30_000;

// The runner reads .ez/rules from the working directory once per process.
// `rules` are the cached records, or a function that writes the cache.
function runWithRuleCache(rules, script, { share = true } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-rule-cache-"));
  try {
    fs.mkdirSync(path.join(dir, ".ez", "rules"), { recursive: true });
    if (typeof rules === "function") rules(dir);
    else fs.writeFileSync(path.join(dir, ".ez", "rules", "test.json"), JSON.stringify({ plugin: "test", analyzerVersion: 1, rules }));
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
    const result = Bun.spawnSync([process.execPath, file], { cwd: dir, env: { ...process.env, EZ_DISABLE_TIER_A: "", EZ_DISABLE_RULE_METADATA: "", EZ_SHARE_RULE_HANDLERS: share ? "1" : "" } });
    expect(result.stderr.toString()).toBe("");
    return JSON.parse(result.stdout.toString());
  } finally {
    fs.rmSync(dir, { recursive: true });
  }
}

// What tools/rule-analyzer.js records for a rule that reads nothing in create().
const sharedRecord = { strategy: "shared-handlers", createReads: [], captures: [] };

test("shared handlers are created once and report on every file", () => {
  for (const strategy of ["shared-handlers", "shared-handlers-via-rewrite"]) {
    const { creates, runs } = runWithRuleCache({ shared: { ...sharedRecord, strategy } }, `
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
}, SUBPROCESS_TIMEOUT);

test("a rule marked as shared still runs after a file it throws or returns nothing on", () => {
  const failures = runWithRuleCache({ shared: sharedRecord }, `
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
}, SUBPROCESS_TIMEOUT);

test("handlers are not shared when create() reads a value that differs between files", () => {
  const read = prop => ({ ...sharedRecord, createReads: [{ prop, kind: "property-read", cls: "static" }] });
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
}, SUBPROCESS_TIMEOUT);

// Rules the analyzer marks as safe to share although create() depends on the file.
const misclassified = {
  "derived": `create(context) {
    const sourceCode = context.sourceCode;
    const text = sourceCode.text;
    return { Identifier(node) { context.report({ node, message: text + sourceCode.getText(node) }); } };
  }`,
  "early": `create(context) {
    const sourceCode = context.sourceCode;
    if (sourceCode.text.startsWith("skip")) return {};
    return { Identifier(node) { context.report({ node, message: sourceCode.getText(node) }); } };
  }`,
  "helper": `create(context) {
    const name = nameOf(context);
    return { Identifier(node) { context.report({ node, message: name }); } };
  }`,
  "alias": `create(context) {
    const ctx = context;
    const name = ctx.filename;
    return { Identifier(node) { context.report({ node, message: name }); } };
  }`,
};

test("a rule cache alone does not make rules share handlers", () => {
  const analyze = dir => {
    const ruleDir = path.join(dir, "rules");
    fs.mkdirSync(ruleDir);
    for (const [name, source] of Object.entries(misclassified)) {
      fs.writeFileSync(path.join(ruleDir, `${name}.js`), `function nameOf(ctx) { return ctx.filename; }\nmodule.exports = { ${source} };`);
    }
    const analyzer = path.join(__dirname, "../../tools/rule-analyzer.js");
    const { exitCode } = Bun.spawnSync([process.execPath, analyzer, "--out", path.join(dir, ".ez/rules"), "--plugin", "test", ruleDir]);
    expect(exitCode).toBe(0);
  };
  const { strategies, differences } = runWithRuleCache(analyze, `
    const rules = ${JSON.stringify(Object.keys(misclassified))};
    const records = require("./.ez/rules/test.json").rules;
    const load = name => [{ meta: { name: "test/" + name }, create: require("./rules/" + name + ".js").create }];
    const differences = [];
    for (const name of rules) {
      const files = ["a.js", "skip.js", "b.js"];
      const alone = Object.fromEntries(files.map(file => [file, run(load(name), file, {})]));
      for (const order of orders(files)) {
        const plugins = load(name), config = {};
        for (const file of order) {
          const got = run(plugins, file, config);
          if (got.join() !== alone[file].join()) differences.push([name, order, file, got, alone[file]]);
        }
      }
    }
    console.log(JSON.stringify({ strategies: rules.map(name => records[name].strategy), differences }));
  `, { share: false });
  // If this changes, the analyzer has learned about these rules (#105).
  expect(strategies).not.toContain("fresh-per-file");
  expect(differences).toEqual([]);
}, SUBPROCESS_TIMEOUT);

test("a cache record with missing or malformed fields does not share handlers", () => {
  const { strategy, createReads, captures } = sharedRecord;
  const records = {
    none: { strategy }, reads: { strategy, captures }, captures: { strategy, createReads },
    nulls: { strategy, createReads: null, captures: null },
    text: { strategy, createReads: "", captures: {} },
    entries: { strategy, createReads: [null], captures },
    chain: { strategy, createReads, captures: [{ varName: "x" }] },
  };
  const creates = runWithRuleCache({ ...records, complete: sharedRecord }, `
    const creates = {};
    for (const name of ${JSON.stringify([...Object.keys(records), "complete"])}) {
      creates[name] = 0;
      const plugins = [{ meta: { name: "test/" + name }, create() { creates[name]++; return { Identifier() {} }; } }];
      const config = {};
      for (const file of ["a.js", "b.js"]) run(plugins, file, config);
    }
    console.log(JSON.stringify(creates));
  `);
  expect(creates).toEqual({ ...Object.fromEntries(Object.keys(records).map(name => [name, 2])), complete: 1 });
}, SUBPROCESS_TIMEOUT);
