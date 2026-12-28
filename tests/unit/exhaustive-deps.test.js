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
  ...(/\\.tsx?$/.test(filename) ? { parser: tsParser } : {}),
  parserOptions: { ecmaFeatures: { jsx: true } },
});
const eslint = (source, filename, plugins, rules) => new Linter().verify(source, [{
  files: ["**/*.jsx", "**/*.ts", "**/*.tsx"], languageOptions: languageOptions(filename), plugins, rules,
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

// Reports of ESLint's own implementation of \`rules\`, in ez and in ESLint. lintSource() uses ez's native ones.
const reportsOfBoth = (source, filename, prefix, rules) => {
  const ids = Object.fromEntries(Object.keys(rules).map(name => [prefix + name, "error"]));
  const pick = m => [m.ruleId, m.line ?? m.loc.start.line, m.column ?? m.loc.start.column + 1, m.message];
  const reports = runPlugins(parseSource(source, { filename }), Object.entries(rules).map(([name, { meta, create, defaultOptions }]) =>
    ({ meta: { ...meta, name: prefix + name }, create, defaultOptions })), { filename, sourceType: "module", tagNames: getTagNames() });
  return { ez: (reports.reports ?? reports).map(pick).sort(), eslint: eslint(source, filename, prefix ? { [prefix.slice(0, -1)]: { rules } } : {}, ids).map(pick).sort() };
};
`;

function run(command, args, options) {
  const child = spawnSync(command, args, { encoding: "utf8", timeout: CHILD_TIMEOUT, killSignal: "SIGKILL", ...options });
  expect({ signal: child.signal, error: child.error?.code }).toEqual({ signal: null, error: undefined });
  return child;
}

/** Run `body` in a child process with `input`, and return what it prints. */
function inChild(body, input, options) {
  const child = run(process.execPath, ["-e", `${PRELUDE}(async () => {${body}})();`], { input: JSON.stringify(input), ...options });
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

  test("default of a destructured prop in an arrow function or function expression", () => {
    checkReports([
      ["arrow", "const A = ({ on = f }) => { useEffect(() => { on(); }, []); return <p/>; };", 1],
      ["function expression", "const A = function ({ on = f }) { useEffect(() => { on(); }, []); return <p/>; };", 1],
      ["object method", "const c = { A({ on = f }) { useEffect(() => { on(); }, []); return <p/>; } };", 1],
      ["outer name", "const on = 1; const A = ({ on = f }) => { useEffect(() => { on(); }, []); return <p/>; };", 1],
    ]);
  }, TEST_TIMEOUT);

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
const C = ({ a = 1 }) => a;
({ a = 1, A } = x);
const o = { m() { return 1; }, get g() { return 2; }, async *n() {}, A };
`;
const VARIED_TS = `
@d() class K { @m() a(@p b, @p() c = 1) { return b + c; } @m b = 1; @m accessor e = 2; @m static get f() { return 1; } @m set f(v) {} constructor(@p private readonly g: string, @p { h }) {} }
@a.b class L { @m c?: string; @m d; }
@a @b export class M extends K {}
export abstract class N<T> { abstract p: T; private q = <T>x; declare r: number; }
const enum E { A, B = 1 }
function gen<const U extends string = "a", V = U>(this: Window, v?: U): v is U { return v!; }
interface I<in T, out U> extends J.K<T> { (a: string): U; new (b): I; readonly [i: string]: any; p?(): void }
type Y<T> = T extends (infer R)[] ? { [k in E]?: R } : [a: string, ...b: T[]] | typeof import("m") | \`a\${string}\`;
namespace S.T { export const u = x as unknown satisfies any; }
declare module "z" { export function w(): void; }
`;
// The decorators that ez parses on classes, except those in the todo below.
const DECORATORS = ["d", "d()", "d()()", "a.b", "a.b()", "get", "a.static()", "(d)", "(d.e)", "(a.b())", "(d)()", "d<T>()", "d<A, B>()", "d<A[]>()",
  "d<{ x: 1; y: 2 }>()", "d<() => void>()", "d(a > b, a < b)", "a!.b", "a?.b", "a?.()", "a`x`", "a`x${1}y${`n`}z`()", "new D()", "this.x"];
const onClasses = d => `@${d} class A {}\n@${d} @z abstract class B {}\n@${d} export class C {}\nf(@${d} class N { m() { return 1; } });\ng(1, @${d} class {});\nmixin(@${d} class extends B {});`;
const onMembers = d => `class K { @${d} x = 1; @${d} m() {} @${d} static readonly y; @${d} [z]() {} @${d} accessor q; @${d} get g() { return 1; } }`;
// The others are an error on a class member in ez's parser.
const ON_MEMBERS = DECORATORS.filter(d => !/^\(d\)\(|\)\(|\?|`|^new/.test(d));

describe("what the rule reads", () => {
  test("nodes have ESLint's keys, and no walk through them goes back up", () => {
    // Without what .tsx does not allow, and what ez has other nodes for: an
    // extended interface, a dotted namespace, `typeof import()` and the rest of a tuple.
    const comparable = VARIED_TS.replace("<T>x", "x as T").replace(" extends J.K<T>", "").replace("S.T", "S").replace(', ...b: T[]] | typeof import("m")', "]");
    const results = inChild(`
      print(input.map(([filename, source]) => inspectBoth(source, filename, program => {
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
      })));`, [["component.jsx", VARIED], ["component.tsx", VARIED], ["component.tsx", comparable]]);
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
          const s = scopes[id(scope)] ??= { upper: null, set: [], variables: [], references: [], through: [], children: [] };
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
          if (id(scope) !== "top") s.through = scope.through.map(r => at(r.identifier));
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
      // References to the name of a function expression, from its own and nested functions.
      "const a = function b() { let c; return function c() { return b + c } }",
      "const a = function b() { return function c() { return function d() { return b + c + d; }; }; };",
      // A local with that name.
      "const a = function b() { var b = 1; b = 2; return b; }",
      "const a = function b(x = b, y = () => b) { { var b = 1; } return () => b; }",
      "const a = function b(b) { b = 2; return b; }",
    ]);
    expect(results.length).toBe(18);
    for (const { ez, eslint } of results) expect(ez).toEqual(eslint);
  }, TEST_TIMEOUT);

  test("references to a local with the name of its function expression", () => {
    const source = "const a = function b() { var b = 1; b = 2; return b; }; a();";
    const { ez, eslint } = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const names = ["no-func-assign", "no-unused-vars", "no-redeclare", "no-shadow"];
      print(reportsOfBoth(input, "a.jsx", "", Object.fromEntries(names.map(name => [name, builtinRules.get(name)]))));`, source);
    expect(ez).toEqual(eslint);
  }, TEST_TIMEOUT);

  test("references move to a parameter with the name of its function expression", () => {
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const names = ["no-func-assign", "no-unused-vars", "no-shadow", "no-use-before-define"];
      print(input.map(source => reportsOfBoth(source, "a.jsx", "", Object.fromEntries(names.map(name => [name, builtinRules.get(name)])))));`, [
      "(function b(x = b, { b } = {}) { return x; })", "(function b(x = () => b, b) { return x; })", "(function b(b, x = b) { return x; })",
      "(function b(x = b) { var b = 1; return x; })",
    ]);
    for (const { ez, eslint } of results) expect(ez).toEqual(eslint);
    expect(results.map(({ ez }) => ez.filter(([id]) => id === "no-unused-vars").length)).toEqual([0, 0, 0, 1]);
  }, TEST_TIMEOUT);

  test("moving references copies the table once", () => {
    const results = inChild(`
      const { set } = Uint32Array.prototype;
      const work = source => {
        const ast = parseSource(source, { filename: "a.js" });
        let copied = 0;
        Uint32Array.prototype.set = function (from, at) { copied += from.length; return set.call(this, from, at); };
        runPlugins(ast, [{ meta: { name: "test/none" }, create: () => ({ Program() {} }) }], { filename: "a.js", tagNames: getTagNames() });
        Uint32Array.prototype.set = set;
        return copied;
      };
      print(input.map(line => [work(line.repeat(200)), work(line.repeat(400))]));`,
    ["(function b() { var b; b; });"]);
    for (const [small, large] of results) {
      expect(small).toBeGreaterThan(0);
      expect(large).toBeLessThan(small * 2.2);
    }
  }, TEST_TIMEOUT);

  test("a destructured parameter with a default is declared in every kind of function", () => {
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      print(input.map(source => reportsOfBoth(source, "a.jsx", "", { "no-undef": builtinRules.get("no-undef") })));`, [
      "memo(function F({ size = 1 }) { return size; })",
      "x(function F({ a: { b = 1 }, c: [{ d = 1 }], ...e }, [{ g = 2 } = {}], ...[{ h = 1 }]) { return () => b + d + e + g + h + zz; })",
      "x({ m({ a = 1 }) { return a; }, set s({ b: { c = 1 } }) { c + d; } })", "class A { m({ a = 1 }) { return a + b; } }",
      "x(({ a = 1 }) => a, a)", "x(function F({ a = 1 }) { return { m() { return a; } }; })",
    ]);
    for (const { ez, eslint } of results) expect(ez).toEqual(eslint);
    expect(results[1].ez.length).toBe(2);
  }, TEST_TIMEOUT);

  test("types in the signature and the body see a parameter with a default", () => {
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      print(input.map(source => reportsOfBoth(source, "a.tsx", "", { "no-undef": builtinRules.get("no-undef") })));`, [
      "(({ a = 1 }) => { let y: typeof a; y; })",
      "(({ a = 1 }, b: typeof a): typeof a => b)",
      "(function ({ a = 1 }, b: typeof a): typeof a { return b; })",
      "({ m({ a = 1 }, b: typeof a): typeof a { let y: typeof a; return y ?? b; } })",
    ]);
    for (const { ez, eslint } of results) {
      expect(ez).toEqual(eslint);
      expect(ez).toEqual([]);
    }
  }, TEST_TIMEOUT);

  test("a parameter with a default shadows an outer name", () => {
    const { ez, eslint } = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const rules = { "no-unused-vars": builtinRules.get("no-unused-vars"), "no-shadow": builtinRules.get("no-shadow") };
      print(reportsOfBoth(input, "a.jsx", "", rules));`, "const a = 1; x(({ a = 2 }) => a);");
    expect(ez).toEqual(eslint);
    expect(ez.map(report => report[0])).toEqual(["no-shadow", "no-unused-vars"]);
  }, TEST_TIMEOUT);

  test("`arguments` references are in source order", () => {
    const { ez, eslint } = inChild(`
      print(inspectBoth(input, "a.jsx", (program, sourceCode) =>
        sourceCode.getScope(program.body[0]).set.get("arguments").references.map(r => r.identifier.range[0])));`,
    "function f() { if (arguments.length) { g(arguments[0]); } return arguments; }");
    expect(ez).toEqual([19, 41, 65]);
    expect(ez).toEqual(eslint);
  }, TEST_TIMEOUT);

  test("walks through the keys end, with core and plugin rules running", () => {
    const fixtures = path.join(__dirname, "../fixtures");
    const inputs = [
      ["varied.js", VARIED.replace(/^  return <.*$/m, "")], ["varied.jsx", VARIED], ["varied.tsx", VARIED],
      ["varied.ts", VARIED_TS], ["decorator.ts", "@(a.b()) class A { @m.obs x = 1; @a @b() [y] = 1; }"],
      ...["ts", "tsx"].flatMap(extension => [
        ...DECORATORS.map(d => [`@${d}.${extension}`, onClasses(d)]), ...ON_MEMBERS.map(d => [`member @${d}.${extension}`, onMembers(d)]),
        [`parameters.${extension}`, "class K { constructor(@(d) private x: string, @(d.e) y = 1, @d() ...z) {} m(@d a, @(d) { b }, @d.e() [c]) {} }"],
        [`shifts.${extension}`, "f(@d<A<B>>() class {}, a > b); f(@d<A<B<C>>>() class { @d<A<B>>() x = a > b; }, a > b);"],
        [`annotations.${extension}`, "for (const { a } of b) {} const [c] = (d: T) => d; function f(e: U) {}"],
      ]),
      ...fs.readdirSync(fixtures).filter(f => f.endsWith(".js")).map(f => [f, fs.readFileSync(path.join(fixtures, f), "utf8")]),
    ];
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const plugins = [...builtinRules].map(([name, rule]) => ({ meta: { ...rule.meta, name }, create: rule.create }));
      for (const [prefix, pkg] of [["unicorn", "eslint-plugin-unicorn"], ["react", "eslint-plugin-react"], ["@typescript-eslint", "@typescript-eslint/eslint-plugin"], ["react-hooks", "eslint-plugin-react-hooks"]]) {
        for (const [name, rule] of Object.entries((req(pkg).default ?? req(pkg)).rules)) {
          if (rule.create) plugins.push({ meta: { ...rule.meta, name: prefix + "/" + name }, create: rule.create });
        }
      }
      const { log } = console;
      console.log = console.warn = () => {}; // two rules tell that they are deprecated
      const settings = { react: { version: "19.0" } };
      const results = input.map(([filename, source]) => {
        const result = { filename, walks: [], again: [], internal: [] };
        const walk = program => {
          const seen = new Set([program]);
          const queue = [program];
          for (const node of queue) for (const key of Object.keys(node)) {
            if (key.startsWith("_")) result.internal.push(node.type + "." + key);
            if (key === "parent" || key === "tokens" || key === "comments") continue;
            for (const child of [node[key]].flat()) {
              if (typeof child?.type !== "string") continue;
              // ez has one node for both names in the shorthand \`{ a }\`, where ESLint has two.
              if (seen.has(child)) { if (!shared(node, child)) result.again.push(node.type + "." + key); continue; }
              seen.add(child);
              queue.push(child);
            }
          }
          result.walks.push(seen.size);
        };
        const shared = (node, child) => (node.type === "Property" && node.shorthand && node.key === child)
          || (node.type === "AssignmentPattern" && node.parent.type === "Property" && node.parent.shorthand && node.left === child);
        const walker = { meta: { name: "test/walk" }, create: () => ({ Program: walk, "Program:exit": walk }) };
        runPlugins(parseSource(source, { filename }), [walker, ...plugins], { filename, settings, tagNames: getTagNames() });
        return result;
      });
      console.log = log;
      print(results);`, inputs, { timeout: 60_000 }); // 16 to 20 s on macos-15-intel
    expect(results.length).toBeGreaterThan(8);
    for (const { filename, walks, again, internal } of results) {
      expect({ filename, again, internal, walks: walks.length }).toEqual({ filename, again: [], internal: [], walks: 2 });
      expect(walks[0]).toBeGreaterThan(5);
      expect(walks[1]).toBe(walks[0]);
    }
  }, 90_000);

  test("the copied identifier of a shorthand default has its own keys", () => {
    const copies = inChild(`
      const found = [];
      const create = () => ({ Identifier(node) { if (node.name === "a" && node.parent.type === "Property") found.push([Object.keys(node), node.type, node.name]); } });
      runPlugins(parseSource("const f = ({ a = 1 }) => 1;", { filename: "a.js" }), [{ meta: { name: "test/keys" }, create }], { filename: "a.js", tagNames: getTagNames() });
      print(found);`, null);
    expect(copies).toEqual([[expect.arrayContaining(["type", "name", "range", "parent"]), "Identifier", "a"]]);
  }, TEST_TIMEOUT);

  test("decorators are only on what they decorate", () => {
    const decorated = inChild(`
      const list = program => {
        const out = [];
        const queue = [program];
        for (const node of queue) {
          for (const { range } of node.decorators ?? []) out.push([node.type, node.name ?? node.key?.name ?? node.id?.name ?? null, input.slice(...range)].join(" "));
          for (const [key, value] of Object.entries(node)) if (key !== "parent" && key !== "tokens" && key !== "comments") {
            for (const child of [value].flat()) if (typeof child?.type === "string") queue.push(child);
          }
        }
        return out.sort();
      };
      print(inspectBoth(input, "a.tsx", list));`,
    "@d() class K { @m() a(@p b, @p() c = 1, @p ...r) {} @m.obs b = 1; @m accessor e = 2; @m static get f() { return 1; } constructor(@p private readonly g: string, @p { h }) {} }\n@a.b class L { @m c?: string; @m d; }\n@a @b export class M {}\nfoo()\nbar");
    expect(decorated.eslint.length).toBeGreaterThan(13);
    expect(decorated.ez).toEqual(decorated.eslint);
  }, TEST_TIMEOUT);

  test("every form of decorator is found, and what it decorates starts there", () => {
    const list = `
      const list = program => {
        const out = [];
        const queue = [program];
        for (const node of queue) {
          if (/^Class(Decl|Expr)|Definition$|^Accessor/.test(node.type)) out.push([node.type, ...node.range, ...node.decorators.flatMap(d => d.range)].join(" "));
          for (const [key, value] of Object.entries(node)) if (key !== "parent" && key !== "tokens" && key !== "comments") {
            for (const child of [value].flat()) if (typeof child?.type === "string") queue.push(child);
          }
        }
        return out.sort();
      };`;
    const input = ["a.ts", "a.tsx"].flatMap(filename => [...DECORATORS.map(onClasses), ...ON_MEMBERS.map(onMembers)].map(source => [source, filename]));
    const results = inChild(`${list}
      print(input.map(([source, filename]) => inspectBoth(source, filename, list)));`, input);
    for (const [i, { ez, eslint }] of results.entries()) {
      expect(eslint.length).toBeGreaterThan(5);
      expect({ source: input[i][0], nodes: ez }).toEqual({ source: input[i][0], nodes: eslint });
    }
  }, TEST_TIMEOUT);

  test("decorators with type arguments that end in >>", () => {
    const result = inChild(`
      const list = (program, sourceCode) => {
        const cls = program.body[0];
        const member = cls.body.body[0];
        return [cls, member].map(node => ({
          start: node.range[0],
          decorators: node.decorators.map(d => [d.range, sourceCode.getText(d)]),
        }));
      };
      print(inspectBoth(input, "a.ts", list));`, "@d<A<B>>() class K { @m<A<B<C>>>() f() {} }");
    expect(result.ez).toEqual(result.eslint);
    expect(result.ez.map(node => node.decorators[0][1])).toEqual(["@d<A<B>>()", "@m<A<B<C>>>()"]);
  }, TEST_TIMEOUT);

  test("nested type ranges end before the next closing angle or assignment", () => {
    const result = inChild(`
      const inspect = (program, sourceCode) => {
        const { id, init } = program.body[0].declarations[0];
        const outer = id.typeAnnotation.typeAnnotation;
        const inner = outer.typeArguments.params[0];
        return {
          ranges: [outer, outer.typeArguments, inner, inner.typeArguments, init].map(node =>
            [node.range, sourceCode.getText(node)]),
          tokens: sourceCode.getTokens(program).slice(-5).map(t => [t.value, t.range]),
        };
      };
      print(inspectBoth(input, "a.ts", inspect));`, "/* 🦊 */ const x: A<B<C>>=value;");
    expect(result.ez).toEqual(result.eslint);
    expect(result.ez.ranges.map(([, text]) => text)).toEqual(["A<B<C>>", "<B<C>>", "B<C>", "<C>", "value"]);
    expect(result.ez.tokens.map(([value]) => value)).toEqual([">", ">", "=", "value", ";"]);
  }, TEST_TIMEOUT);

  test("decorators in a file with a syntax error make no parent cycle", () => {
    const { depths, linted } = inChild(`
      const { nodeView } = req("./estree-adapter");
      const depths = input.map(source => {
        const ast = parseSource(source, { filename: "a.ts" });
        getTagNames();
        for (let i = 1; i < ast.nodeCount; i++) nodeView(ast, i)?.decorators;
        let longest = 0;
        for (let i = 1; i < ast.nodeCount; i++) {
          let depth = 0;
          for (let n = nodeView(ast, i); n && depth < 1000; n = n.parent) depth++;
          longest = Math.max(longest, depth);
        }
        return longest;
      });
      const { rules } = req("@typescript-eslint/eslint-plugin");
      console.error = process.stderr.write = () => true; // ez warns that it does not use the parser
      await lintSource(input[0], { noConfigLookup: true, filename: "a.ts", plugins: [{ prefix: "@typescript-eslint", plugin: { rules } }],
        languageOptions: { parser: { ...tsParser, meta: { name: "@babel/eslint-parser" } } },
        rules: { "@typescript-eslint/explicit-member-accessibility": "error", "no-loop-func": "error", "no-shadow": "error" } });
      print({ depths, linted: true });`, ["class S{@c w(){}", "class S { @c w() { x = { } }", "@@d class A {}", "class S { @c w() {} }"]);
    for (const longest of depths) expect(longest).toBeLessThan(1000);
    expect(linted).toBe(true);
  }, TEST_TIMEOUT);

  // es-parser rejects the other modifiers here. For typescript-eslint `default` is a modifier of `name`.
  for (const field of ["default", "async", "accessor"]) {
    test(`a decorated field called ${field} is not a modifier of the next one`, () => {
      const source = `class A {\n  @Prop() ${field}\n  @Prop() name: string\n}`;
      const { members, reports } = inChild(`
        const { builtinRules } = req("eslint/use-at-your-own-risk");
        let members;
        const inspect = { meta: { name: "test/inspect" }, create: () => ({ ClassBody(node) {
          members = node.body.map(m => [m.key.name, m.range, m.decorators.map(d => d.range)]);
        } }) };
        const rule = builtinRules.get("lines-between-class-members");
        const options = { filename: "a.ts", tagNames: getTagNames() };
        runPlugins(parseSource(input, options), [inspect], options);
        const found = runPlugins(parseSource(input, options), [{ meta: { ...rule.meta, name: "lines-between-class-members" }, create: rule.create }], options);
        print({ members, reports: (found.reports ?? found).map(m => m.message) });`, source);
      const second = source.lastIndexOf("@");
      expect(members).toEqual([
        [field, [12, 20 + field.length], [[12, 19]]],
        ["name", [second, second + 20], [[second, second + 7]]],
      ]);
      expect(reports).toEqual(["Expected blank line between class members."]);
    }, TEST_TIMEOUT);
  }

  test("the type annotation of a pattern is its own", () => {
    const { ez, eslint } = inChild(`
      print(inspectBoth(input, "a.tsx", (program, sourceCode) => program.body.flatMap(node =>
        ((node.left ?? node).declarations ?? node.params).map(n => (n.id ?? n).typeAnnotation?.range ?? null))));`,
    "for (const { a } of b) {}\nconst [c] = (d: T) => d;\nconst { e }: U = (g: T) => g;\nlet [h]: V;\nfunction f({ i }: W, [j]) {}");
    expect(ez).toEqual(eslint);
    expect(ez.filter(range => range !== null).length).toBe(3);
  }, TEST_TIMEOUT);

  test("the decorators of an identifier do not scan the statements before it", () => {
    const inClass = line => ["@d class K {\n", line, "}"];
    const forms = [
      ["", "foo()\n", ""], ["@d class K { x = [", "a > b, ", "] }"], ["@d class K { x = [", "a < b, ", "] }"], ["@d class K { x = [", "a >> b, a >>> b, ", "] }"],
      ...["x = (a, b) => a > b", "x = a > (b)", "x = (a)", "x = a[b]", "x = a.b", "x = a!", "x = a?.b", "x = `a`", "x = `${a}` > b", "x = {}", "get", "static x",
        "@a.b x = a > b", "@a<T>() @b(c > d) x = 1", "@a<A<B>>() x = 1", "@(a) x", "@a<", "@a<(", "@a("].map(line => inClass(line + "\n")),
      ["", "@a() ", "class K {}"], ["@d", ".a", " class K {}"], ["", "f(@a(", ""],
    ];
    const results = inChild(`
      const { nodeView } = req("./estree-adapter");
      const work = source => {
        const ast = parseSource(source, { filename: "a.ts" });
        getTagNames();
        let reads = 0;
        const counted = target => new Proxy(target, { get(_, key) {
          if (typeof key === "string" && /^[0-9]/.test(key)) reads++;
          const value = target[key];
          return typeof value === "function" ? value.bind(target) : value;
        } });
        const text = ast.source;
        Object.defineProperty(ast, "source", { value: { slice(...a) { reads++; return text.slice(...a); }, charCodeAt: i => text.charCodeAt(i) } });
        ast._decoratorStartByEnd = undefined; // read again from the counted tokens
        ast._tokTags = counted(ast._tokTags);
        for (let i = 1; i < ast.nodeCount; i++) nodeView(ast, i)?.decorators;
        return reads;
      };
      print(input.map(([before, line, after]) => [100, 200, 400].map(n => work(before + line.repeat(n) + after))));`, forms);
    for (const [i, [small, medium, large]] of results.entries()) {
      expect({ form: forms[i], linear: large - medium <= (medium - small) * 2.2 + 50 }).toEqual({ form: forms[i], linear: true });
    }
  }, TEST_TIMEOUT);

  test("the type annotation of a pattern does not scan the nodes after it", () => {
    const results = inChild(`
      const { nodeView } = req("./estree-adapter");
      const work = source => {
        const ast = parseSource(source, { filename: "a.ts" });
        getTagNames();
        const nodes = [];
        for (let i = 1; i < ast.nodeCount; i++) if (/Pattern$/.test(nodeView(ast, i)?.type)) nodes.push(nodeView(ast, i));
        let reads = 0;
        for (const key of ["_nodeTags", "_parentData"]) {
          const target = ast[key];
          ast[key] = new Proxy(target, { get(_, i) {
            reads++;
            return typeof target[i] === "function" ? target[i].bind(target) : target[i];
          } });
        }
        for (const node of nodes) if (node.typeAnnotation) throw new Error("annotated");
        return [nodes.length, reads];
      };
      print(input.map(line => [work(line.repeat(200)), work(line.repeat(400))]));`,
    ["((x = 1) => {});", "(function b(x = b, b) { b; });", "for (const { a } of b);", "for (const [a] of b);"]);
    for (const [[count, small], [, large]] of results) {
      expect(count).toBeGreaterThanOrEqual(200);
      expect(large).toBeLessThan(small * 2.2);
    }
  }, TEST_TIMEOUT);

  test("reading a list again does not complete its nodes again", () => {
    const N = 3000;
    const results = inChild(`
      const { completeNode } = req("./node-keys");
      getTagNames();
      print(input.map(([key, source]) => {
        const ast = parseSource(source, { filename: "a.js" });
        const find = node => key in node && Array.isArray(node[key]) && node[key].length >= ${N} ? node
          : [node.body, node.expression].flat().filter(Boolean).map(find).find(Boolean);
        const node = find(completeNode(ast.root(), ast));
        const list = node[key];
        let reads = 0;
        // Every pass over the list reads its elements.
        const first = list[0];
        Object.defineProperty(list, 0, { get() { reads++; return first; } });
        for (const child of list.slice(1)) if (child.parent[key].length !== list.length) throw new Error(key);
        return [key, reads];
      }));`, [
      ["body", "a;".repeat(N)], ["elements", `([${"1,".repeat(N)}])`],
      ["properties", `({${"a:1,".repeat(N)}})`], ["arguments", `f(${"1,".repeat(N)})`],
    ]);
    expect(results.map(([key]) => key)).toEqual(["body", "elements", "properties", "arguments"]);
    for (const [key, reads] of results) expect({ key, few: reads < 5 }).toEqual({ key, few: true });
  }, TEST_TIMEOUT);

  test("every node type of the parser has its keys", () => {
    const missing = inChild(`
      const { nodeKeys } = req("./node-keys");
      const { AST_NODE_TYPES } = req("@typescript-eslint/types");
      print([...new Set([...getTagNames(), ...Object.values(AST_NODE_TYPES)])].filter(type => nodeKeys(type, true) === null).sort());`, null);
    // nodeView() returns what is in the parentheses, and the others are not in the tree that rules get.
    const never = ["ErrorNode", "FormalParameters", "ParenthesizedExpression", "TSParenthesizedType"];
    expect(missing.filter(type => !/^TS(Abstract|Async|Declare|Export|Private|Protected|Public|Readonly|Static)Keyword$/.test(type))).toEqual(never);
  }, TEST_TIMEOUT);

  test("keys that are modifiers in TypeScript", () => {
    const { ez, eslint } = inChild(`
      print(inspectBoth("const enum E {} enum F {} function f<const T, U>() {} interface I<in T, in out U> {}", "a.tsx", program => program.body.map(node =>
        [node.const, ...(node.typeParameters?.params ?? []).map(p => [p.const, p.in, p.out])])));`, null);
    expect(ez).toEqual(eslint);
  }, TEST_TIMEOUT);

  test("cost analysis sees the rule's own callback", () => {
    const access = inChild(`
      const { completeVisitorNodes } = req("./node-keys");
      const { _classifyRuleAccess } = req("./eslint-runner");
      const visitors = completeVisitorNodes({ A(node) { node.eslintUsed = true; }, B(node) { return node.references; }, C() {} }, {});
      print(["A", "B", "C"].map(key => _classifyRuleAccess(visitors[key])));`, null);
    expect(access).toEqual(["writer", "reader", "independent"]);
  }, TEST_TIMEOUT);
});

describe("a type with the name of a parameter", () => {
  test("is not the parameter", () => {
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const { rules } = req("@typescript-eslint/eslint-plugin");
      print(input.map(source => [
        reportsOfBoth(source, "a.ts", "", { "no-undef": builtinRules.get("no-undef"), "no-unused-vars": builtinRules.get("no-unused-vars") }),
        reportsOfBoth(source, "a.ts", "@typescript-eslint/", { "no-unused-vars": rules["no-unused-vars"] }),
      ]));`, [
      "type a = 1; export const f = (a: number): a => 1 as any;",
      "type a = 1; export function f(a: number, b: a) { return [a, b]; }",
      "export const o = { m(b: b) {} }; type b = 1;",
      "interface a {} export class C { m(a: number) { let x: a; return [a, x!]; } }",
    ]);
    for (const [i, result] of results.entries()) {
      for (const { ez, eslint } of result) expect([i, ez]).toEqual([i, eslint]);
    }
  }, TEST_TIMEOUT);

  test("no-undef reports it when nothing else has the name", () => {
    const { ez, eslint } = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      print(reportsOfBoth(input, "a.ts", "", { "no-undef": builtinRules.get("no-undef") }));`,
    "(({ T = 1 }: { T: T }) => { let x: T; T; })");
    expect(ez).toEqual(eslint);
    expect(ez.length).toBe(2);
  }, TEST_TIMEOUT);

  // Both rules, through runPlugins and as the plugin's rule.
  const expectSameReports = sources => {
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const { rules } = req("@typescript-eslint/eslint-plugin");
      const names = ["no-unused-vars", "no-undef", "no-useless-assignment"];
      print(input.map(source => [
        reportsOfBoth(source, "a.ts", "", Object.fromEntries(names.map(name => [name, builtinRules.get(name)]))),
        reportsOfBoth(source, "a.ts", "@typescript-eslint/", { "no-unused-vars": rules["no-unused-vars"], "consistent-type-imports": rules["consistent-type-imports"] }),
      ]));`, sources);
    for (const [i, result] of results.entries()) {
      for (const { ez, eslint } of result) expect([sources[i], ez]).toEqual([sources[i], eslint]);
    }
  };

  test("`typeof` a parameter does not use it for typescript-eslint", () => {
    expectSameReports([
      "export const f = (a: number): typeof a => 1;",
      "export const f = ({ a }: any, b: typeof a) => b;",
      "export const f = (a = 1, b?: typeof a) => b;",
      "export const f = (a: { b: 1 }): typeof a.b => 1;",
      "export function f(a: number): Array<typeof a> { return []; }",
    ]);
  }, TEST_TIMEOUT);

  test("is not a parameter of a type signature", () => {
    expectSameReports([
      "export type F = (Node: Node) => Node; interface Node {}",
      "export interface I { m(a: a): a; new (a: a): a; (b: b): b } type a = 1; type b = 1;",
      "declare function f(a: a): a; type a = 1; export { f };",
      "export function g(cb: (Error: Error) => void) { cb(new Error()); }",
      "export abstract class C { abstract m(a: a): a; } type a = 1;",
      "export declare class C { m(a: a): a; } type a = 1;",
      "export function f(a: a): a; export function f(a: any) { return a; } type a = 1;",
      "export class C { m(a: a): a; m(a: any) { return a; } } type a = 1;",
      "export type F = new (a: a) => a; type a = 1;",
      "export type F = (a: a) => void; type a = 1;",
    ]);
  }, TEST_TIMEOUT);

  test("a signature in a parameter type does not change the reports about the function", () => {
    expectSameReports([
      "export function f(x: (v: string) => void, y: (w: any) => void) {}",
      "export var a = function then<U>(x?: (v: string) => U, y?: new (w: any) => U) {};",
    ]);
  }, TEST_TIMEOUT);

  test("`this` in a method without a body does not break typescript-eslint's rule", () => {
    const { ez, eslint } = inChild(`
      const { rules } = req("@typescript-eslint/eslint-plugin");
      print(reportsOfBoth(input, "a.ts", "@typescript-eslint/", { "no-unused-vars": rules["no-unused-vars"] }));`,
    "declare class C { m(this: Window, x: number): void; } export { C };");
    expect(ez).toEqual(eslint);
    expect(ez).toEqual([]);
  }, TEST_TIMEOUT);

  test("the core rule keeps its reports when both no-unused-vars run", () => {
    const { ez, eslint } = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const { rules } = req("@typescript-eslint/eslint-plugin");
      const sonarjs = req("eslint-plugin-sonarjs");
      const all = [["no-unused-vars", builtinRules.get("no-unused-vars")], ["@typescript-eslint/no-unused-vars", rules["no-unused-vars"]],
        ["sonarjs/no-built-in-override", (sonarjs.default ?? sonarjs).rules["no-built-in-override"]]];
      const reports = runPlugins(parseSource(input, { filename: "a.ts" }), all.map(([name, { meta, create, defaultOptions }]) =>
        ({ meta: { ...meta, name }, create, defaultOptions })), { filename: "a.ts", sourceType: "module", tagNames: getTagNames() });
      const core = messages => messages.filter(m => m.ruleId === "no-unused-vars").map(m => [m.line ?? m.loc.start.line, m.column ?? m.loc.start.column + 1]).sort();
      print({ ez: core(reports.reports ?? reports), eslint: core(eslint(input, "a.ts", {}, { "no-unused-vars": "error" })) });`,
    "function f(n: typeof f): string; function f(n: any) { return n; } export { f };");
    expect(ez).toEqual(eslint);
    expect(ez.length).toBe(1);
  }, TEST_TIMEOUT);

  test("the superclass of a class expression is a value", () => {
    expectSameReports([
      "export function f(C: any) { return class extends C {}; }",
      "export const f = (C: any) => class X extends C<string> {};",
      "export function f<T>(C: T) { return class extends C.x {}; }",
    ]);
  }, TEST_TIMEOUT);

  // es-parser declares no type parameters for class expressions, so only `Base` is compared.
  test("a superclass after type parameters that end in `>>` is a value", () => {
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const rules = { "no-unused-vars": builtinRules.get("no-unused-vars"), "no-undef": builtinRules.get("no-undef") };
      print(input.map(source => {
        const { ez, eslint } = reportsOfBoth(source, "a.ts", "", rules);
        const base = reports => reports.filter(report => report[3].includes("Base"));
        return { ez: base(ez), eslint: base(eslint) };
      }));`, [
      "export function f(Base: any) { return class<T extends Array<Array<number>>> extends Base {} }",
      "export function f(Base: any) { return class X<T = Map<string, Set<number>>> extends Base {} }",
      "export function f(Base: any) { return class<T = Array<Array<Array<number>>>> extends Base {} }",
      "export function f(Base: any) { return class<T = Array<'<'>> extends Base {} }",
      "export function f(Base: any) { return class<T = Array</* > */ number>> extends Base {} }",
    ]);
    for (const { ez, eslint } of results) expect([ez, eslint]).toEqual([[], []]);
  }, TEST_TIMEOUT);

  test("a type parameter is not the value of the same name", () => {
    expectSameReports([
      'import * as E from "m"; export const f = <E>(e: E) => E.left(e);',
      'import * as E from "m"; export function f<E>(e: E) { return E.left(e); }',
      "const E = 1; export const f = <E>(e: E) => [E, e];",
      "export const f = <E>(E: E) => E;",
    ]);
  }, TEST_TIMEOUT);

  test("can be a type of TypeScript's libraries", () => {
    expectSameReports([
      "export function f(PropertyDescriptor: PropertyDescriptor) { return PropertyDescriptor }",
      "export function f(ArrayBufferLike: ArrayBufferLike) { return ArrayBufferLike }",
    ]);
  }, TEST_TIMEOUT);

  test("`typeof` in the annotation of a constant leaves its stores alone", () => {
    const { ez, eslint } = inChild(`
      const sonarjs = req("eslint-plugin-sonarjs");
      const rules = { "no-dead-store": (sonarjs.default ?? sonarjs).rules["no-dead-store"] };
      print(reportsOfBoth(input, "a.ts", "sonarjs/", rules));`,
    "let a: number; a = 1; export const c: typeof a = 2; export function f() { let b = 1; b = 2; const d: typeof b = 3; return d; }");
    expect(ez).toEqual(eslint);
  }, TEST_TIMEOUT);

  test("is the next symbol with a type meaning", () => {
    expectSameReports([
      'import { P } from "m"; export const X = function P(x: any, P: P) { return [x, P]; };',
      'import a from "m"; export const f = (x: any, a: a) => [x, a];',
    ]);
  }, TEST_TIMEOUT);

  test("stays on the parameter when it can be a type without a symbol", () => {
    const sources = [
      "export function f(Record: Record<string, number>) { return Record; }",
      "export class C { m(Partial: Partial<{}>) { return Partial; } }",
      "export let v: (Record: Record<string, number>) => void;",
      "export class C { m<T>(T: T): T { return T; } }",
      "export const o = { m<T>(T: T): T { return T; } };",
      "export interface I { <T>(T: T): T; m<U>(U: U): U }",
      "export abstract class C { abstract m<T>(T: T): T }",
    ];
    const results = inChild(`
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const rules = { "no-undef": builtinRules.get("no-undef") };
      print([
        input.map(source => reportsOfBoth(source, "a.ts", "", rules).ez),
        await Promise.all(input.map(source => lintSource(source, { noConfigLookup: true, filename: "a.ts", rules: { "no-unused-vars": "error", "no-undef": "error" } }))),
      ]);`, sources);
    for (const [i, source] of sources.entries()) {
      expect([source, results[0][i], results[1][i]]).toEqual([source, [], []]);
    }
  }, TEST_TIMEOUT);
});

describe("native rules", () => {
  const lines = source => inChild(`
    const rules = { "no-undef": "error", "no-use-before-define": "error" };
    const messages = await lintSource(input, { noConfigLookup: true, rules, filename: "a.ts" });
    print(messages.map(m => [m.ruleId, m.column]));`, source);

  test("a method parameter is not used during the initialization of the object", () => {
    expect(lines("export const o = { m({ a = 1 }, b: number) { a; b; }, set s(c: number) { c; } };")).toEqual([]);
  }, TEST_TIMEOUT);

  test("a type with the name of a parameter is not the parameter", () => {
    expect(lines("export const f = ({ T = 1 }: { T: T }) => { T; };")).toEqual([["no-undef", 35]]);
  }, TEST_TIMEOUT);

  test("no-undef distinguishes types and values with shared names", () => {
    const results = inChild(`
      const options = { noConfigLookup: true, filename: "a.ts", rules: { "no-undef": "error" } };
      print(await Promise.all(input.map(async source => (await lintSource(source, options)).map(d => d.message))));`, [
      "const Box = 0; type Box<T> = T; export const x: Box<number> = Box;",
      "const Record = 1; export type X = Record<string, string>; export const y = Record;",
      "export type X = Record<string, string>;",
      "const OnlyValue = 1; export type X = OnlyValue;",
      "type OnlyType = string; export const x = OnlyType;",
      "export type X = typeof Record; Record;",
    ]);
    expect(results).toEqual([[], [], [], ["'OnlyValue' is not defined."], ["'OnlyType' is not defined."], ["'Record' is not defined.", "'Record' is not defined."]]);
  }, TEST_TIMEOUT);
});

test("the function of a shorthand method has its own scope when its code path starts", () => {
  const { ez, eslint } = inChild(`
    const { builtinRules } = req("eslint/use-at-your-own-risk");
    print(reportsOfBoth(input, "a.js", "", { "no-useless-assignment": builtinRules.get("no-useless-assignment") }));`,
  "module.exports = { create(c) { const [a] = c.options; return { n() { a; } }; } };");
  expect(ez).toEqual(eslint);
  expect(ez).toEqual([]);
}, TEST_TIMEOUT);

test("a computed method key is outside the method's code path", () => {
  const results = inChild(`
    const { builtinRules } = req("eslint/use-at-your-own-risk");
    print(input.map(source => reportsOfBoth(source, "a.js", "", { "no-useless-assignment": builtinRules.get("no-useless-assignment") })));`, [
    "const foo = Symbol(); export class B { [foo]() {} }",
    "const foo = Symbol(); export class B { get [foo]() { return 1; } set [foo](v) { v; } }",
    "const foo = Symbol(); export const o = { [foo]() {}, get [foo]() { return 1; }, async *[foo]() {} };",
    "const a = 1, b = 2; export class B { static [a ? b : a]() {} [`${a}`](x = b) { x; } }",
  ]);
  for (const { ez, eslint } of results) {
    expect(ez).toEqual(eslint);
    expect(ez).toEqual([]);
  }
}, TEST_TIMEOUT);

test("a function at the end of a branch leaves the outer code path as ESLint does", () => {
  const results = inChild(`
    const { builtinRules } = req("eslint/use-at-your-own-risk");
    print(input.map(source => reportsOfBoth(source, "a.ts", "", { "consistent-return": builtinRules.get("consistent-return") })));`, [
    "function f() { x ? (e): void => { g(e); } : u; return 1; }",
    "function f() { x ? function () {} : u; return 1; }",
    "function f() { x ? y => () => y : u; return 1; }",
    "function f() { x ? u : () => {}; return 1; }",
  ]);
  for (const { ez, eslint } of results) expect(ez).toEqual(eslint);
}, TEST_TIMEOUT);

describe("binding kinds", () => {
  test("no-unused-vars accepts the members of an exported enum", () => {
    const { ez, eslint } = inChild(`
      const { rules } = req("@typescript-eslint/eslint-plugin");
      print(reportsOfBoth(input, "a.tsx", "@typescript-eslint/", { "no-unused-vars": rules["no-unused-vars"] }));`, "export enum A{B,C}\nenum D{E}");
    expect(ez).toEqual(eslint);
    expect(ez.length).toBe(1);
  }, TEST_TIMEOUT);

  test("the core no-unused-vars reports enum members, before the plugin's rule marks them as used", () => {
    const results = inChild(`
      const { rules } = req("@typescript-eslint/eslint-plugin");
      const { builtinRules } = req("eslint/use-at-your-own-risk");
      const both = { "no-unused-vars": builtinRules.get("no-unused-vars"), "@typescript-eslint/no-unused-vars": rules["no-unused-vars"] };
      const pick = m => [m.ruleId, m.message].join(" ");
      print([Object.keys(both), Object.keys(both).reverse()].map(ids => {
        const reports = runPlugins(parseSource(input, { filename: "a.tsx" }), ids.map(id => ({ meta: { ...both[id].meta, name: id }, create: both[id].create, defaultOptions: both[id].defaultOptions })),
          { filename: "a.tsx", sourceType: "module", tagNames: getTagNames() });
        return { ez: (reports.reports ?? reports).map(pick).sort(),
          eslint: eslint(input, "a.tsx", { "@typescript-eslint": { rules } }, Object.fromEntries(ids.map(id => [id, "error"]))).map(pick).sort() };
      }));`, "export enum E { A, B }\nenum F { C }");
    for (const { ez, eslint } of results) expect(ez).toEqual(eslint);
    // In ESLint the plugin's rule also hides them from the core rule when it comes first.
    expect(results.map(({ ez }) => ez.length)).toEqual([5, 2]);
  }, TEST_TIMEOUT);

  test("definition types are those of @typescript-eslint/scope-manager", () => {
    const { defTypes, known, enumMember, types } = inChild(`
      const { _readBindingKinds } = req("./eslint-runner");
      const names = req("./index").getBindingKindNames();
      const { DefinitionType } = req("@typescript-eslint/scope-manager");
      const { ez, eslint } = inspectBoth("type A<T> = T; function f<U>(a: U) {} enum E { M } namespace N {} interface I {} class C {} ", "a.tsx", (program, { scopeManager }) =>
        scopeManager.scopes.flatMap(s => s.variables).flatMap(v => v.defs.map(d => [v.name, d.type, d.node.type, d.name.type].join(" "))).sort());
      const { defTypes, kinds } = _readBindingKinds(names);
      print({ defTypes, known: Object.values(DefinitionType), enumMember: [defTypes[kinds.enum_member], DefinitionType.TSEnumMember], types: { ez, eslint } });`, null);
    expect(defTypes.filter(type => !known.includes(type))).toEqual([]);
    expect(enumMember[0]).toBe(enumMember[1]);
    expect(types.ez).toEqual(types.eslint);
  }, TEST_TIMEOUT);

  test("a missing or unknown kind name is an error", () => {
    const messages = inChild(`
      const { _readBindingKinds } = req("./eslint-runner");
      const names = req("./index").getBindingKindNames();
      const messageOf = list => { try { _readBindingKinds(list); return null; } catch (e) { return e.message; } };
      print([messageOf(names), messageOf(names.filter(n => n !== "enum_member")), messageOf([...names, "new_kind"])]);`, null);
    expect(messages).toEqual([null, expect.stringMatching(/"enum_member".*reinstall ez/), expect.stringMatching(/"new_kind".*reinstall ez/)]);
  }, TEST_TIMEOUT);

  test("a native module without the names is an error that tells what to do", () => {
    const message = inChild(`
      delete req("../zig-out/lib/ez.node").bindingKindNames;
      try { req("./index").getBindingKindNames(); print(null); } catch (e) { print(e.message); }`, null);
    expect(message).toMatch(/does not match.*make napi.*or reinstall ez/);
  }, TEST_TIMEOUT);
});
