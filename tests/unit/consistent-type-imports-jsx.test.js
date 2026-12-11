"use strict";
// Native consistent-type-imports: an import named by parserOptions.jsxPragma
// (any JSX element or fragment) or parserOptions.jsxFragmentName (fragments)
// is referenced by the JSX factory, as in typescript-eslint's scope manager,
// so it isn't reported as type-only. settings.react.pragma plays no part.
const { test, expect } = require("bun:test");
const { lintSourceNative, buildNativeConfig } = require("../../js/index");

function count(code, parserOptions, settings) {
  const cfg = { rules: { "consistent-type-imports": "warn" } };
  if (parserOptions) cfg.languageOptions = { parserOptions };
  if (settings) cfg.settings = settings;
  return lintSourceNative(code, { config: buildNativeConfig(cfg), lang: "tsx" }).length;
}

const NAMED_H = "import { h } from 'lib';\nexport const C: h.FC = () => <div/>;\n";
const FRAGMENT = "import { Fragment } from 'react';\nexport const C: Fragment = () => <>x</>;\n";
const DEFAULT_H = "import h from 'lib';\nexport const C: h.FC = () => <div/>;\n";

// typescript-eslint's own valid cases (issue 2455).
test("named import matching jsxPragma is not type-only", () => {
  expect(count(NAMED_H, { jsxPragma: "h" })).toBe(0);
});

test("named import matching jsxFragmentName is not type-only", () => {
  expect(count(FRAGMENT, { jsxFragmentName: "Fragment" })).toBe(0);
});

test("default import matching jsxPragma is not type-only", () => {
  expect(count(DEFAULT_H, { jsxPragma: "h" })).toBe(0);
});

test("without the parser option, the same imports are type-only", () => {
  expect(count(NAMED_H)).toBe(1);
  expect(count(FRAGMENT)).toBe(1);
  expect(count(DEFAULT_H)).toBe(1);
});

test("settings.react.pragma does not change scope analysis", () => {
  expect(count(DEFAULT_H, undefined, { react: { pragma: "h" } })).toBe(1);
});

test("jsxFragmentName needs a fragment, not just an element", () => {
  const code = "import { Fragment } from 'react';\nexport const C: Fragment = () => <div/>;\n";
  expect(count(code, { jsxFragmentName: "Fragment" })).toBe(1);
});
