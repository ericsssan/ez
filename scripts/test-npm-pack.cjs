// Exercise the installed tarball outside the checkout, including hoisted dependencies.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { execFileSync, spawnSync } = require("node:child_process");
const root = path.resolve(__dirname, "..");
const temp = fs.mkdtempSync(path.join(os.tmpdir(), "ez-pack-"));
const env = { ...process.env, NODE_PATH: "" };
function run(cmd, args, cwd = temp) {
  return execFileSync(cmd, args, { cwd, env, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
}
try {
  const packed = JSON.parse(run("npm", ["pack", "--json", "--pack-destination", temp], path.join(root, "js")))[0];
  const files = new Set(packed.files.map(f => f.path));
  for (const name of ["bin/ez.js", "bin/ez-lsp.js", "config-loader.js", "rule-pool-worker.js", "type-ffi.js"]) assert(files.has(name), name);
  fs.writeFileSync(path.join(temp, "package.json"), JSON.stringify({ private: true }));
  run("npm", ["install", "--ignore-scripts", "--no-audit", "--no-fund", path.join(temp, packed.filename)]);
  const installed = path.join(temp, "node_modules/@ericsssan/ez");
  fs.copyFileSync(process.env.EZ_PACK_BINDING || path.join(root, "zig-out/lib/ez.node"), path.join(installed, "ez.node"));
  assert.match(run(path.join(temp, "node_modules/.bin/ez"), ["--version"]), /0\.1\.0/);
  fs.writeFileSync(path.join(temp, "fixture.js"), "debugger;\n");
  fs.writeFileSync(path.join(temp, "eslint.config.cjs"), "module.exports = [{ rules: { \"no-debugger\": \"error\" } }];\n");
  const result = spawnSync(path.join(temp, "node_modules/.bin/ez"), ["lint", "--json", "fixture.js"], { cwd: temp, env, encoding: "utf8" });
  assert.equal(result.status, 1, result.stderr + result.stdout);
  assert.match(result.stdout, /no-debugger/);
  console.log("Packed CLI smoke test passed");
} finally {
  fs.rmSync(temp, { recursive: true, force: true });
}
