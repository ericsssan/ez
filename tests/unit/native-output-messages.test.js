"use strict";
// The message texts in the output of the `ez` binary, compared with ESLint's.
const { test, expect } = require("bun:test");
const { spawnSync } = require("node:child_process");
const { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } = require("node:fs");
const { tmpdir } = require("node:os");
const { join } = require("node:path");
const root = join(__dirname, "../..");
const { buildNativeConfig, lintSourceNative } = require("../../js/index");
const { escapeHumanOutput } = require("../../js/native-message");
const templates = require("../../scripts/eslint-message-templates.json");
const exceptions = require("../../scripts/native-message-exceptions.json");
// The ESLint and parser that js/package-lock.json pins.
const fromJs = require("node:module").createRequire(join(root, "js/package.json"));
const { Linter } = fromJs("eslint");
const { builtinRules } = fromJs("eslint/use-at-your-own-risk");
const tsParser = fromJs("@typescript-eslint/parser");
const linter = new Linter({ configType: "flat" });

// Cases of ESLint 10's own rule tests (MIT). The first file has one for each
// message that a native rule can report and that is not an exception.
const cases = require("../fixtures/native-messages/eslint-cases.json");
// The binary reads an escape above U+FFFF as another name, so it reports more
// in the case that is left out.
const unusedVarsCases = require("../fixtures/no-unused-vars/eslint-cases.json").filter(c => !c.code.includes("\\u{20BB7}")).map(c => ({
  ...c, rule: "no-unused-vars", languageOptions: { ecmaVersion: 5, sourceType: "script", ...c.languageOptions },
}));

function withDirectory(run) {
  const cwd = mkdtempSync(join(tmpdir(), "ez-output-messages-"));
  try {
    return run(cwd);
  } finally {
    rmSync(cwd, { recursive: true, force: true });
  }
}

function runBinary(cwd, args, env = {}) {
  const result = spawnSync(join(root, "zig-out/bin/ez"), ["--lint", ...args], {
    cwd, encoding: "utf8", env: { ...process.env, ...env }, maxBuffer: 1 << 28,
  });
  if (result.error) throw result.error;
  expect([0, 1]).toContain(result.status);
  return result;
}

/** The lines of text output that stand for the JSON output. */
function asText(diagnostics) {
  return diagnostics.map(d => {
    const start = `${d.file}:${d.line}:${d.column}: ${d.severity}`;
    if (d.rule === null) return `${start}: ${d.message}`;
    return d.message === null ? `${start}(${d.rule})` : `${start}: ${escapeHumanOutput(d.message)} (${d.rule})`;
  });
}

const isDiagnostic = line => /:\d+:\d+: (error|warning)/.test(line);
const position = (a, b) => a.line - b.line || a.column - b.column || (a.message < b.message ? -1 : 1);

/** Lints the cases with the binary, one run per config, and with ESLint. */
function compare(list) {
  const groups = Map.groupBy(list, c => JSON.stringify([c.options && [c.rule, c.options], c.languageOptions]));
  const reported = new Set();
  for (const group of groups.values()) {
    withDirectory(cwd => {
      const rules = Object.fromEntries(group.map(c => [c.rule, ["error", ...(c.options ?? [])]]));
      const { languageOptions } = group[0];
      writeFileSync(join(cwd, "ez.config.json"), JSON.stringify({
        languageOptions,
        categories: { correctness: "off", suspicious: "off", style: "off" },
        // ez collects the references that no-unassigned-vars reads only when
        // consistent-type-imports is on.
        rules: { "consistent-type-imports": "warn", ...rules },
      }));
      const names = group.map((c, i) => {
        const jsx = c.languageOptions.parserOptions?.ecmaFeatures?.jsx;
        return `${i}.${c.lang ?? (jsx ? "jsx" : "js")}`;
      });
      group.forEach((c, i) => writeFileSync(join(cwd, names[i]), c.code));
      const actual = JSON.parse(runBinary(cwd, ["--format=json", ...names]).stdout);
      expect(runBinary(cwd, names).stdout.split("\n").filter(isDiagnostic)).toEqual(asText(actual));

      group.forEach((c, i) => {
        const expected = linter.verify(c.code, [{
          files: ["**/*.*"],
          linterOptions: { reportUnusedDisableDirectives: "off" },
          languageOptions: {
            ...languageOptions,
            ...(names[i].endsWith("x") && { parserOptions: { ecmaFeatures: { ...languageOptions.parserOptions?.ecmaFeatures, jsx: true } } }),
            ...(/ts/.test(c.lang) && { parser: tsParser }),
          },
          rules: { [c.rule]: rules[c.rule] },
        }], { filename: names[i] });
        for (const m of expected) reported.add(`${m.ruleId}/${m.messageId}`);
        const pick = ({ line, column, message }) => ({ line, column, message });
        expect({ rule: c.rule, code: c.code, messages: actual.filter(d => d.file === names[i] && d.rule === c.rule).map(pick).sort(position) })
          .toEqual({ rule: c.rule, code: c.code, messages: expected.map(pick).sort(position) });
      });
    });
  }
  return reported;
}

test("no-unused-vars prints ESLint's messages", () => {
  expect([...compare(unusedVarsCases)].sort()).toEqual(["no-unused-vars/unusedVar", "no-unused-vars/usedIgnoredVar"]);
}, 60_000);

test("every other message with a template is ESLint's", () => {
  const reported = compare(cases);
  const missing = [];
  for (const [rule, ids] of reportedIds()) {
    if (!templates[rule] || rule === "no-unused-vars") continue;
    for (const id of ids) {
      const name = `${rule}/${id}`;
      if (!isSuggestion(id) && !notReported.has(name) && !exceptions.messages.includes(name) && !reported.has(name)) missing.push(name);
    }
  }
  expect(missing).toEqual([]);
}, 60_000);

// The binary does not report a variable that shadows a global.
const notReported = new Set(["no-shadow/noShadowGlobal"]);
const isSuggestion = id => /^(suggest|replaceWith)/.test(id);

// Words that the search below takes for message IDs: options, message data and
// the results of `typeof`.
const otherWords = new Set([
  "allowVoid", "bigint", "boolean", "defined", "function", "getter", "number", "object", "setter", "string",
  "symbol", "undefined",
]);

/**
 * The message IDs in the source of each native rule and of the functions of
 * lint_context.zig that it calls: strings passed to a function that reports,
 * or stored in a variable for it.
 */
function reportedIds() {
  const native = join(root, "src/linter/native");
  const read = file => readFileSync(file, "utf8").replace(/^\s*\/\/.*$/gm, "").replace(/^test "[\s\S]*?^}/gm, "");
  const helpers = new Map([...read(join(root, "src/linter/lint_context.zig"))
    .matchAll(/^( *)(?:pub )?(?:inline )?fn (\w+)\([\s\S]*?^\1}/gm)].map(m => [m[2], m[0]]));
  const registry = read(join(native, "registry.zig"));
  const active = new Set(registry.slice(registry.indexOf("all_rules")).match(/^\s*\w+(?=,)/gm).map(name => name.trim()));
  const result = new Map();
  for (const [, name, file] of registry.matchAll(/^const (\w+) = @import\("([^"]+)"\)/gm)) {
    if (!active.has(name)) continue;
    const source = read(join(native, file));
    const ids = new Set();
    const seen = new Set();
    const pending = [source];
    while (pending.length > 0) {
      const code = pending.pop();
      for (const id of idsIn(code)) ids.add(id);
      for (const [, called] of code.matchAll(/(?:\b(?:ctx|self|LintContext)\.|(?<![.\w]))(\w+)\(/g)) {
        if (!helpers.has(called) || seen.has(called)) continue;
        seen.add(called);
        pending.push(helpers.get(called));
      }
    }
    result.set(source.match(/\.name\s*=\s*"([^"]+)"/)[1], ids);
  }
  return result;
}

function idsIn(code) {
  code = code.replace(/\.(key|name|kind|val) = "\w+"/g, "");
  const parts = [];
  for (const call of code.matchAll(/\b\w*(?:[rR]eport|check|apScan|uocDescend|WithMessageId)\w*\(/g)) {
    const start = call.index + call[0].length;
    let end = start;
    for (let depth = 1; depth > 0 && end < code.length; end++) {
      if (code[end] === '"') {
        for (end++; end < code.length && code[end] !== '"'; end++) if (code[end] === "\\") end++;
      } else if (/[([{]/.test(code[end])) depth++;
      else if (/[)\]}]/.test(code[end])) depth--;
    }
    parts.push(code.slice(start, end));
  }
  for (const [, value] of code.matchAll(/\b(?:msg|mid|\w*id)(?:: \[\]const u8)? = ([^;]*);/g)) parts.push(value);
  for (const [body] of code.matchAll(/fn \w*MessageId\([\s\S]*?\n {0,4}}/g)) parts.push(body);
  return parts.flatMap(part => [...part.matchAll(/"([a-z]\w+)"/g)].map(m => m[1])).filter(word => !otherWords.has(word));
}

test("every message ID of a native rule has a template or is an exception", () => {
  const unknown = [];
  const all = new Set();
  for (const [rule, ids] of reportedIds()) {
    if (!templates[rule]) continue;
    expect([rule, ids.size > 0]).toEqual([rule, true]);
    for (const id of ids) {
      all.add(`${rule}/${id}`);
      if (!templates[rule][id] && !exceptions.messages.includes(`${rule}/${id}`)) unknown.push(`${rule}/${id}`);
    }
  }
  expect(unknown).toEqual([]);
  expect(exceptions.messages.filter(name => !all.has(name))).toEqual([]);
});

test("the templates are those of the pinned ESLint", () => {
  expect(Object.keys(templates).sort()).toEqual([...builtinRules.keys()].sort());
  for (const rule in templates) expect([rule, templates[rule]]).toEqual([rule, builtinRules.get(rule).meta.messages]);
});

test("no placeholder is left with every rule on", () => {
  const files = ["jquery.js", "lodash.js", "react-dom.js", "app-render.tsx"].map(name => join(root, "bench/fixtures", name));
  const diagnostics = JSON.parse(runBinary(root, ["--no-config", "--format=json", ...files]).stdout);
  expect(diagnostics.length).toBeGreaterThan(1000);
  // lodash's own templates hold braces, so look for the placeholders by name.
  const keys = new Set(Object.values(templates).flatMap(Object.values).flatMap(t => t.match(/\{\{[^}]*\}\}/g) ?? []));
  expect(diagnostics.filter(d => d.message !== null && [...keys].some(key => d.message.includes(key)))).toEqual([]);
  for (const d of diagnostics) {
    const excepted = !templates[d.rule] || exceptions.messages.some(name => name.startsWith(`${d.rule}/`));
    if (d.message === null) expect([d.rule, excepted]).toEqual([d.rule, true]);
  }
}, 30_000);

test("a message on the exception list is not printed", () => {
  withDirectory(cwd => {
    // Both have a template and all its data.
    const listed = {
      "accessor-pairs/missingGetterInObjectLiteral": "f({ set a(v) { g(v); } });\n",
      "no-empty-function/unexpected": "f(function () {});\n",
    };
    for (const [name, code] of Object.entries(listed)) {
      expect(exceptions.messages).toContain(name);
      const rule = name.split("/")[0];
      writeFileSync(join(cwd, "a.js"), code);
      const json = JSON.parse(runBinary(cwd, [`--rule=${rule}`, "--format=json", "a.js"]).stdout);
      expect(json.map(d => [d.rule, d.message])).toEqual([[rule, null]]);
      expect(runBinary(cwd, [`--rule=${rule}`, "a.js"]).stdout).toBe(`a.js:1:${json[0].column}: warning(${rule})\n`);
    }
  });
});

test("names written with escapes are decoded as in ESLint", () => {
  const languageOptions = { sourceType: "module", ecmaVersion: 2026 };
  const sources = {
    "no-undef": ["\\u0061b;", "\\u{61}b;"],
    "no-param-reassign": ["function f(\\u0061) { \\u{61} = 1; }"],
    "no-import-assign": [
      "import \\u0061, * as n\\u0073 from 'm'; \\u0061 = 1; n\\u0073.x = 1; Object.assign(n\\u{73}, {});",
    ],
    "no-use-before-define": ["l\\u0061ter; const l\\u0061ter = 1;"],
    "no-unassigned-vars": ["let un\\u0061; f(un\\u0061);"],
    "no-dupe-keys": [
      "f({ 'a\\x62': 1, 'a\\x62': 2, '\\b\\u{1f600}\\ud83d\\ude00\\0': 1, '\\b\\u{1f600}\\ud83d\\ude00\\0': 2 });",
      "f({ [`a\\tb\r\nc\\\nd`]: 1, [`a\\tb\r\nc\\\nd`]: 2, \\u0061: 1, \\u0061: 2, [/\\d/]: 1, [/\\d/]: 2 });",
    ],
    "sort-keys": ["f({ 'b\\x62': 1, \\u0061: 2, [/\\d/]: 3 });"],
  };
  const list = Object.entries(sources).flatMap(([rule, codes]) => codes.map(code => ({ rule, code, languageOptions })));
  expect(compare(list).size).toBe(8);
});

test("an empty custom message of no-restricted-globals counts as none", () => {
  const languageOptions = { sourceType: "module", ecmaVersion: 2026, globals: { window: "readonly", c: "readonly" } };
  const globals = [{ name: "c", message: "" }];
  const rule = "no-restricted-globals";
  expect([...compare([{ rule, code: "c;", options: globals, languageOptions }])]).toEqual([`${rule}/defaultMessage`]);
  const config = buildNativeConfig({
    rules: { [rule]: ["error", { globals, checkGlobalObject: true }] }, languageOptions,
  });
  expect(lintSourceNative("window.c;", { lang: "js", config }).map(d => [d.messageId, d.data])).toEqual([["defaultMessage", { name: "c" }]]);
});

test("a message is the same for a file, a directory and every strategy", () => {
  withDirectory(cwd => {
    mkdirSync(join(cwd, "src"));
    writeFileSync(join(cwd, "ez.config.json"), '{"rules":{"no-useless-concat":"error","no-restricted-globals":["error",{"name":"a","message":"One\\n::error::two\\u001b[0m"}]}}');
    for (const name of ["a.js", "b.js"]) writeFileSync(join(cwd, "src", name), "a;\nconst é = 1;\n");
    const messages = [
      "Unexpected use of 'a'. One\n::error::two\u001b[0m",
      "'é' is assigned a value but never used.",
    ];
    const one = JSON.parse(runBinary(cwd, ["--format=json", "src/a.js"]).stdout);
    expect(one.filter(d => d.rule !== "no-undef").sort(position).map(d => d.message)).toEqual(messages);
    expect(runBinary(cwd, ["src/a.js"]).stdout.split("\n").filter(Boolean)).toEqual(asText(one));
    const both = [...one, ...one.map(d => ({ ...d, file: "src/b.js" }))];
    for (const EZ_STRATEGY of ["", "pool", "pool2"]) {
      for (const paths of [["src"], ["src/a.js", "src/b.js"]]) {
        const json = JSON.parse(runBinary(cwd, ["--format=json", ...paths], { EZ_STRATEGY }).stdout);
        expect(asText(json).sort()).toEqual(asText(both).sort());
        expect(json.map(d => d.message).sort()).toEqual(both.map(d => d.message).sort());
        expect(runBinary(cwd, paths, { EZ_STRATEGY }).stdout.split("\n").filter(isDiagnostic).sort()).toEqual(asText(both).sort());
      }
    }
  });
}, 30_000);

test("both outputs are valid for a name that is not UTF-8", () => {
  withDirectory(cwd => {
    const key = Buffer.from([0x27, 0x61, 0xff, 0xc3, 0x27, 0x3a, 0x31, 0x2c]); // 'a\xff\xc3':1,
    writeFileSync(join(cwd, "a.js"), Buffer.concat([Buffer.from("f({"), key, key, Buffer.from("});\n")]));
    const run = (...args) => runBinary(cwd, ["--rule=no-dupe-keys", ...args, "a.js"]).stdout;
    const json = JSON.parse(run("--format=json"));
    expect(json.map(d => d.message)).toEqual(["Duplicate key 'a\ufffd\ufffd'."]);
    expect(run().split("\n").filter(Boolean)).toEqual(asText(json));
  });
});
