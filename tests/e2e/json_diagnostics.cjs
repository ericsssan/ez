const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { mkdtempSync, rmSync, writeFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join, resolve } = require('node:path');

const bin = resolve(process.argv[2]);
const cwd = mkdtempSync(join(tmpdir(), 'ez-json-'));
const file = 'a"b\\c.js';

function run(...args) {
  const result = spawnSync(bin, args, { cwd, encoding: 'utf8' });
  if (result.error) throw result.error;
  return result;
}

try {
  writeFileSync(join(cwd, file), String.raw`let \u0065val;` + '\n');
  const message = String.raw`'\u0065val' is not allowed as a binding name in strict mode`;
  const parsed = run('--no-config', '--format=json', file);
  assert.deepStrictEqual(JSON.parse(parsed.stdout), [
    { severity: 'error', message, file, line: 1, column: 5, offset: 4 },
  ]);
  assert.strictEqual(parsed.stderr, `${file}:1:5: error: ${message}\n`);
  assert.strictEqual(parsed.status, 0);

  writeFileSync(join(cwd, file), 'debugger;\n');
  const clean = run('--no-config', '--format=json', file);
  assert.deepStrictEqual(JSON.parse(clean.stdout), []);
  assert.strictEqual(clean.stderr, '');
  assert.strictEqual(clean.status, 0);

  const config = 'ez.config.json';
  writeFileSync(join(cwd, config), JSON.stringify({ rules: { 'no-debugger': 'error' } }));
  for (const target of [file, '.']) {
    const lint = run('--lint', `--config=${config}`, '--format=json', target);
    assert.deepStrictEqual(JSON.parse(lint.stdout), [
      { file, line: 1, column: 1, severity: 'error', rule: 'no-debugger', message: "Unexpected 'debugger' statement." },
    ]);
    assert.strictEqual(lint.stderr, '');
    assert.strictEqual(lint.status, 1);
  }
} finally {
  rmSync(cwd, { recursive: true, force: true });
}
