"use strict";
const { test, expect } = require("bun:test");
const fs = require("fs");
const vm = require("vm");
const path = require("path");

// Run the real server with an in-memory transport and public API diagnostics.
async function publish(text, diagnostic) {
  const messages = [];
  const context = vm.createContext({
    require(name) {
      if (name === "./api") return { createLinter: async () => async () => [diagnostic], applyFixes: () => text };
      if (name === "./config-loader") return { FLAT_NAMES: [], LEGACY_NAMES: [] };
      if (name === "./ts-services") throw new Error("disabled");
      return require(name);
    },
    process: { stdin: { on() {}, resume() {} }, stdout: { write(frame) { messages.push(JSON.parse(frame.slice(frame.indexOf("\r\n\r\n") + 4))); } } },
    Buffer, setTimeout, clearTimeout,
  });
  vm.runInContext(fs.readFileSync(path.join(__dirname, "../../js/lsp-server.js"), "utf8"), context);
  context.text = text;
  await vm.runInContext(`workspaceRoot = "/project"; docs.set("file:///project/test.js", {text, version: 1, diags: null}); _lintAndPublish("file:///project/test.js")`, context);
  vm.runInContext(`_onCodeAction(1, {textDocument: {uri: "file:///project/test.js"}, range: _diagRange(docs.get("file:///project/test.js").diags[0])})`, context);
  return JSON.parse(JSON.stringify(messages));
}

for (const prefix of ["var b = 1;", "const s = \"😀\";"]) {
  test(`LSP diagnostics and quick fixes use zero-based UTF-16 after ${prefix}`, async () => {
    const messages = await publish(prefix + ";", {
      line: 1, column: prefix.length + 1, endLine: 1, endColumn: prefix.length + 2,
      message: "extra semicolon", severity: 2, ruleId: "no-extra-semi", fix: {range: [prefix.length, prefix.length + 1], text: ""},
    });
    const range = {start: {line: 0, character: prefix.length}, end: {line: 0, character: prefix.length + 1}};
    expect(messages[0].params.diagnostics[0].range).toEqual(range);
    expect(messages[1].result[0].diagnostics[0].range).toEqual(range);
  });
}

test("LSP missing endpoints fall back to the start", async () => {
  const messages = await publish("x", {line: 2, column: 1, message: "error", severity: 2});
  expect(messages[0].params.diagnostics[0].range).toEqual({start: {line: 1, character: 0}, end: {line: 1, character: 0}});
});
