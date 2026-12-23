"use strict";
// react-hooks/exhaustive-deps must finish, and report what it reports in ESLint.
// It walks nodes by their keys and compares scopes by identity, so the keys and
// the scopes of ez have to match ESLint's as well.
//
// A loop that never ends also blocks the test runner's own time limit. Linting
// therefore happens in a child process that is killed when it takes too long.
const { test, expect, describe } = require("bun:test");
const { spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const CHILD_TIMEOUT = 20_000;
const TEST_TIMEOUT = 30_000;
const JS_DIR = path.resolve(__dirname, "../../js");
const HANGING = "function A({ on }) { useEffect(() => { on(); }, []); return <div/>; }";

const PRELUDE = `
const { createRequire } = require("node:module");
const req = createRequire(${JSON.stringify(path.join(JS_DIR, "api.js"))});
const { lint, lintSource } = req("./api");
const { runPlugins } = req("./eslint-runner");
const { parseSource, getTagNames } = req("./index");
const { Linter } = req("eslint");
const tsParser = req("@typescript-eslint/parser");
const hooks = req("eslint-plugin-react-hooks");
const input = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
const print = value => console.log(JSON.stringify(value));
const languageOptions = filename => ({
  ...(filename.endsWith("x") && filename.includes(".ts") ? { parser: tsParser } : {}),
  parserOptions: { ecmaFeatures: { jsx: true } },
});
const eslint = (source, filename, plugins, rules) => new Linter().verify(source, [{
  files: ["**/*.jsx", "**/*.tsx"], languageOptions: languageOptions(filename), plugins, rules,
}], { filename });
const ezConfig = { noConfigLookup: true, plugins: [{ prefix: "react-hooks", plugin: hooks }], rules: { "react-hooks/exhaustive-deps": "error" } };
// What \`inspect\` returns for the Program node, in ez and in ESLint.
const inspectBoth = (source, filename, inspect) => {
  const out = [];
  const create = context => ({ Program(node) { out.push(inspect(node, context.sourceCode)); } });
  runPlugins(parseSource(source, { filename }), [{ meta: { name: "test/inspect" }, create }], { filename, tagNames: getTagNames() });
  const messages = eslint(source, filename, { test: { rules: { inspect: { create } } } }, { "test/inspect": "error" });
  if (out.length !== 2) throw new Error(JSON.stringify(messages));
  return { ez: out[0], eslint: out[1] };
};
`;

function run(command, args, options) {
  const child = spawnSync(command, args, { encoding: "utf8", timeout: CHILD_TIMEOUT, killSignal: "SIGKILL", ...options });
  expect({ signal: child.signal, error: child.error?.code }).toEqual({ signal: null, error: undefined });
  return child;
}

/** Run `body` in a child process with `input`, and return what it prints. */
function inChild(body, input) {
  const child = run(process.execPath, ["-e", `${PRELUDE}(async () => {${body}})();`], { input: JSON.stringify(input) });
  expect(child.stderr).toBe("");
  return JSON.parse(child.stdout);
}

/** Each case is [title, source, number of reports]. Every one is linted as .jsx and .tsx. */
function checkReports(cases, extensions = ["jsx", "tsx"]) {
  const input = cases.flatMap(([title, source, count]) =>
    extensions.map(extension => ({ title, source, count, filename: `component.${extension}` })));
  const results = inChild(`
    const pick = m => ({ ruleId: m.ruleId, message: m.message, severity: m.severity, line: m.line, column: m.column,
      endLine: m.endLine, endColumn: m.endColumn, fix: m.fix ?? null,
      suggestions: (m.suggestions ?? []).map(({ desc, fix }) => ({ desc, fix })) });
    const results = [];
    for (const { source, filename } of input) results.push({
      ez: (await lintSource(source, { ...ezConfig, filename })).map(pick),
      eslint: eslint(source, filename, { "react-hooks": hooks }, ezConfig.rules).map(pick),
    });
    print(results);`, input);
  for (const [i, { title, filename, count }] of input.entries()) {
    expect({ title, filename, reports: results[i].ez }).toEqual({ title, filename, reports: results[i].eslint });
    expect({ title, filename, count: results[i].ez.length }).toEqual({ title, filename, count });
  }
}

describe("a prop destructured in the parameter (#106)", () => {
  test("lintSource() reports what ESLint reports", () => {
    checkReports([["issue", HANGING, 1]]);
  }, TEST_TIMEOUT);

  test("lint() and the CLI finish", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "ez-exhaustive-deps-"));
    try {
      const file = path.join(dir, "component.jsx");
      fs.writeFileSync(file, HANGING);
      fs.writeFileSync(path.join(dir, "eslint.config.mjs"), `
        import hooks from ${JSON.stringify(require.resolve(path.join(JS_DIR, "node_modules/eslint-plugin-react-hooks")))};
        export default [{ files: ["**/*.jsx"], plugins: { "react-hooks": hooks }, rules: { "react-hooks/exhaustive-deps": "error" } }];`);
      const [result] = inChild("print(await lint([input], ezConfig));", file);
      expect(result.diagnostics.map(d => [d.line, d.column, d.endLine, d.endColumn, d.suggestions[0].desc]))
        .toEqual([[1, 49, 1, 51, "Update the dependencies array to be: [on]"]]);

      const cli = run(process.execPath, [path.join(JS_DIR, "bin/ez.js"), "lint", file], { cwd: dir });
      expect(cli.stdout).toContain("1:49");
      expect(cli.stdout).toContain("missing dependency: 'on'");
      expect(cli.status).toBe(1);
    } finally {
      fs.rmSync(dir, { recursive: true });
    }
  }, TEST_TIMEOUT);
});

describe("reports equal ESLint's", () => {
  for (const hook of ["useEffect", "useLayoutEffect", "useCallback", "useMemo"]) {
    test(hook, () => {
      const component = deps => `function A({ a, b }) {\n  const x = ${hook}(() => { return a + b; }, ${deps});\n  return <p>{x}</p>;\n}`;
      checkReports([
        ["missing", component("[a]"), 1],
        ["all missing", component("[]"), 1],
        ["complete", component("[a, b]"), 0],
        ["duplicate", component("[a, b, a]"), 1],
        ["outer value", `const outer = {};\n${component("[a, b, outer.x]")}`, 1],
        ["not a list", component("a"), 2],
        ["not a simple expression", component("[a, b, f(a)]"), 1],
        ["unnecessary", component("[a, b, window]"), 1],
      ]);
    }, TEST_TIMEOUT);
  }

  test("props", () => {
    checkReports([
      ["props object", "function A(props) { useEffect(() => { log(props.a, props.b.c); }, []); return <p/>; }", 1],
      ["called from props", "function A(props) { useEffect(() => { props.on(); }, []); return <p/>; }", 1],
      ["default, rename and rest", "function A({ a = 1, b: { c }, ...rest }) { useEffect(() => { log(a, c, rest); }, [a]); return <p/>; }", 1],
      ["destructured in the body", "function A(props) { const { a, b: [c] } = props; useEffect(() => { log(a, c); }, [c]); return <p/>; }", 1],
      ["optional chain", "function A(props) { const h = props?.a?.h; useEffect(() => { log(props?.a.b, h); }, []); return <p/>; }", 1],
    ]);
  }, TEST_TIMEOUT);

  test("refs and state", () => {
    checkReports([
      ["ref", "function A() { const r = useRef(null); useEffect(() => { r.current = 1; }, []); return <p ref={r}/>; }", 0],
      ["ref in the cleanup", "function A() { const r = useRef(null); useEffect(() => { return () => { r.current.stop(); }; }, []); return <p ref={r}/>; }", 1],
      ["ref.current as a dependency", "function A() { const r = useRef(null); useEffect(() => { log(r.current); }, [r.current]); return <p ref={r}/>; }", 1],
      ["ref from props", "function A({ r }) { useEffect(() => { r.current = 1; }, []); return <p/>; }", 1],
      ["setter", "function A() { const [n, setN] = useState(0); useEffect(() => { setN(1); }, []); return <p>{n}</p>; }", 0],
      ["updater form", "function A() { const [n, setN] = useState(0); useEffect(() => { setN(n + 1); }, []); return <p/>; }", 1],
      ["setter without a list", "function A() { const [n, setN] = useState(0); useEffect(() => { setN({}); }); return <p>{n}</p>; }", 1],
      ["dispatch", "function A() { const [s, dispatch] = useReducer(r, {}); useEffect(() => { dispatch({ s }); }, []); return <p/>; }", 1],
    ]);
  }, TEST_TIMEOUT);

  test("functions inside and outside the component", () => {
    checkReports([
      ["outside", "function f() {} const g = () => {}; function A() { useEffect(() => { f(); g(); }, []); return <p/>; }", 0],
      ["inside, using nothing", "function A() { function f() { log(1); } const g = () => log(2); useEffect(() => { f(); g(); }, []); return <p/>; }", 0],
      ["inside, using a prop", "function A({ a }) { function f() { log(a); } useEffect(() => { f(); }, []); return <p/>; }", 1],
      ["inside, as a dependency", "function A({ a }) { function f() { log(a); } useEffect(() => { f(); }, [f]); return <p/>; }", 1],
      ["inside, calling each other", "function A({ a }) { const f = () => { g(); }; function g() { log(a); f(); } useEffect(() => { f(); }, []); return <p/>; }", 1],
      ["inside the effect", "function A({ a }) { useEffect(() => { function f() { const b = a; return () => b; } f(); }, []); return <p/>; }", 1],
      ["nested blocks and functions", "function A({ a }) { if (a) { log(a); } useEffect(() => { for (const x of a) { (() => { log(x, a.b); })(); } }, []); return <p/>; }", 1],
      ["async effect", "function A({ a }) { useEffect(async () => { await a(); }, [a]); return <p/>; }", 1],
      ["object made on every render", "function A({ a }) { const o = { a }; useEffect(() => { log(o); }, [o]); return <p/>; }", 1],
    ]);
  }, TEST_TIMEOUT);

  test("custom hooks and kinds of component", () => {
    checkReports([
      ["custom hook", "function useThing(id, on) { const v = useMemo(() => id * 2, []); useEffect(() => { on(v); }, [v]); return v; }", 2],
      ["custom hook result", "function A() { const v = useThing(); useEffect(() => { log(v); }, []); return <p/>; }", 1],
      ["arrow component", "const A = ({ on }) => { useEffect(() => { on(); }, []); return <p/>; };", 1],
      ["arrow without braces", "const A = ({ on }) => useCallback(() => on(), []);", 1],
      ["function expression", "const A = function ({ on }) { useEffect(() => { on(); }, []); return <p/>; };", 1],
      ["named function expression", "const A = function A({ on }) { const [a, setA] = useState(0); useEffect(() => { on(a); setA(1); }, []); return <p/>; };", 1],
      ["memo and forwardRef", "const A = React.memo(forwardRef(function A({ on }, ref) { React.useEffect(() => { on(ref); }, []); return <p/>; }));", 1],
      ["exported default", "export default function A({ on }) { useEffect(() => { on(); }, [on]); return <p/>; }", 0],
    ]);
  }, TEST_TIMEOUT);

  // The parser declares no binding for `a` in ({ a = 1 }) => {}, nor in function
  // expressions and object methods, so its missing dependency is not reported.
  test.todo("default of a destructured prop in an arrow function or function expression");

  test("TypeScript syntax", () => {
    checkReports([
      ["typed props", "type P = { on: () => void }; const A: React.FC<P> = ({ on }: P) => { useEffect(() => { on(); }, []); return <p/>; };", 1],
      ["casts", "function A({ a }: { a?: { b: number } }) { const r = useRef<number>(null!); useEffect(() => { log((a as any).b, a!.b, r.current); }, [] as const); return <p/>; }", 1],
      ["generic", "function A<T,>({ a }: { a: T }) { useMemo<T>(() => { const x: typeof a = a; return x; }, []); return <p/>; }", 1],
      ["optional chain wrapped again", "function A(props: any) { const top = props?.h; useEffect(() => { log(top, props?.h?.i); }, []); return <p/>; }", 1],
    ], ["tsx"]);
  }, TEST_TIMEOUT);
});

const VARIED = `
import x, { y as z } from "m";
const A = function A({ a = 1, ...rest }, [b]) {
  const { c, d: [e] } = rest;
  function f(g) { const h = () => { let i = a?.b.c; return i ?? g; }; return h(...e); }
  for (const j of b) { try { f(j); } catch ({ k }) { log(k, \`\${c}\`, /re/u, 1n); } }
  class B extends z { #p = 1; static q() { return this.#p; } }
  return <x.y s={a} {...rest}>text{f(b)}<br/></x.y>;
};
if (x) { label: while (!A) { break label; } } else delete x.y;
`;

describe("what the rule reads", () => {
  test("nodes have ESLint's keys, and no walk through them goes back up", () => {
    const results = inChild(`
      print(input.map(filename => inspectBoth(${JSON.stringify(VARIED)}, filename, program => {
        // The keys of each node type, following every key except \`parent\`.
        const keys = {};
        const seen = new Set();
        const queue = [program];
        const upward = [];
        for (const node of queue) {
          if (seen.has(node)) continue;
          seen.add(node);
          keys[node.type] = Object.keys(node).filter(k => k !== "tokens" && k !== "comments").sort();
          for (const [key, value] of Object.entries(node)) {
            if (key === "parent" || key === "tokens" || key === "comments") continue;
            for (const child of Array.isArray(value) ? value : [value]) {
              if (typeof child?.type !== "string") continue;
              for (let up = node; up; up = up.parent) if (up === child) upward.push(node.type + "." + key);
              queue.push(child);
            }
          }
        }
        return { keys, upward };
      })));`, ["component.jsx", "component.tsx"]);
    for (const { ez, eslint } of results) {
      expect(Object.keys(eslint.keys).length).toBeGreaterThan(40);
      expect(ez).toEqual(eslint);
      expect(ez.upward).toEqual([]);
    }
  }, TEST_TIMEOUT);

  test("parent chains end at the program", () => {
    const { ez, eslint } = inChild(`
      print(inspectBoth("function A(p) { const h = p?.a.b; f(p?.c()); }", "component.tsx", (program, sourceCode) => {
        const chains = [];
        for (const scope of sourceCode.scopeManager.scopes) for (const { identifier } of scope.references) {
          const chain = [];
          for (let node = identifier; node && chain.length < 50; node = node.parent) chain.push(node.type);
          chains.push(chain.join(" < "));
        }
        return chains.sort();
      }));`, null);
    expect(ez).toEqual(eslint);
    expect(ez.filter(chain => chain.includes("ChainExpression")).length).toBe(2);
  }, TEST_TIMEOUT);

  test("scopes, definitions and references", () => {
    const results = inChild(`
      const inspect = (program, { scopeManager }) => {
        const at = node => node && node.type + "@" + node.range;
        // ez has one top scope where ESLint has global and module.
        const id = scope => scope && (scope.upper === null || scope.type === "module" ? "top" : scope.type + " " + at(scope.block));
        const scopes = {};
        const visit = scope => {
          const s = scopes[id(scope)] ??= { upper: null, set: [], variables: [], references: [], children: [] };
          if (id(scope) !== "top") s.upper = id(scope.upper);
          for (const [name, v] of scope.set) if (v.defs.length) s.set.push(name);
          for (const v of scope.variables) if (v.defs.length) s.variables.push([v.name, id(v.scope),
            v.defs.map(d => [d.type, at(d.name), at(d.node)]), v.references.map(r => at(r.identifier))]);
          for (const r of scope.references) {
            // ez keeps the write by a parameter's default on the variable only.
            if (r.init && r.resolved?.defs[0]?.type === "Parameter") continue;
            s.references.push([at(r.identifier), id(r.from), r.isRead(), r.isWrite(),
            r.resolved?.defs.length ? [r.resolved.name, id(r.resolved.scope)] : null]);
          }
          for (const child of scope.childScopes) {
            if (child.upper !== scope) throw new Error("child scope with another upper scope");
            if (id(child) !== "top") s.children.push(id(child));
            visit(child);
          }
        };
        visit(scopeManager.scopes[0]);
        for (const s of Object.values(scopes)) for (const key in s) if (Array.isArray(s[key])) s[key] = s[key].map(x => JSON.stringify(x)).sort();
        return scopes;
      };
      print(input.flatMap(source => ["component.jsx", "component.tsx"].map(filename => inspectBoth(source, filename, inspect))));`, [
      HANGING,
      "function A(props, [b]) { const { c } = props; if (c) { let d = b; f(d); } try { f(c); } catch (e) { f(e); } class B { m(x) { return x; } } return new B(c); }",
      "function A(p, q = () => p) { const a = p; { let b = a; } function f() { return a; } return () => { const c = f(q); }; }",
      "const a = function a() { let a = 1; return a; }; const b = function b() { return b; }; (function c() { function c() {} c(); })();",
    ]);
    expect(results.length).toBe(8);
    for (const { ez, eslint } of results) expect(ez).toEqual(eslint);
  }, TEST_TIMEOUT);
});
