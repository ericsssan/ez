"use strict";
// A config that fails to load, or an explicit config path that does not
// exist, is a fatal error (as in ESLint). Only "no config found during
// auto-discovery" falls back to the defaults (#15).
const { test, expect } = require("bun:test");
const path = require("path");
const fs = require("fs");
const os = require("os");
const { loadLanguageSettings } = require("../../js/api");

function tmpDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "ez-cfg-"));
}

test("config with a syntax error throws with the config path", async () => {
  const dir = tmpDir();
  const cfg = path.join(dir, "eslint.config.mjs");
  fs.writeFileSync(cfg, 'export default [{ rules: { "no-debugger": "error" } ];\n');
  await expect(loadLanguageSettings(null, dir)).rejects.toThrow(cfg);
});

test("config that throws while loading is an error", async () => {
  const dir = tmpDir();
  fs.writeFileSync(path.join(dir, "eslint.config.cjs"), 'require("./missing-module-xyz");\n');
  await expect(loadLanguageSettings(null, dir)).rejects.toThrow(/Failed to load config file/);
});

test("explicit config path that does not exist throws", async () => {
  const dir = tmpDir();
  await expect(loadLanguageSettings("nope/eslint.config.js", dir)).rejects.toThrow(/Config file not found/);
});

test("no config found during auto-discovery falls back to defaults", async () => {
  const dir = tmpDir();
  const s = await loadLanguageSettings(null, dir);
  expect(s.entries).toEqual([]);
});
