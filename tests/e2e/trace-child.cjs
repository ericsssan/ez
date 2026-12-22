const { spawn } = require('node:child_process');
const { writeSync } = require('node:fs');

const [suite, command, ...args] = process.argv.slice(2);
const strategy = process.env.EZ_STRATEGY;
const invocation = [
  ...(strategy === undefined ? [] : [`EZ_STRATEGY=${strategy || 'default'}`]),
  ...[command, ...args].map((arg) => JSON.stringify(arg)),
].join(' ');
const timeoutMs = 15_000;
const started = performance.now();
const elapsed = () => `${Math.round(performance.now() - started)}ms`;
const log = (message) => writeSync(3, `[e2e ${suite}] ${message}: ${invocation}\n`);

log('start');
const child = spawn(command, args, { stdio: 'inherit', detached: true });
let timedOut = false;
const timer = setTimeout(() => {
  timedOut = true;
  log(`timeout after ${elapsed()}`);
  // The child is its own process group so the deadline covers descendants.
  try {
    process.kill(-child.pid, 'SIGKILL');
  } catch (error) {
    if (error.code !== 'ESRCH') throw error;
  }
}, timeoutMs);

child.on('error', (error) => {
  log(`could not start (${error.message})`);
});
child.on('close', (code, signal) => {
  clearTimeout(timer);
  log(`exit ${code ?? signal ?? 'spawn failed'} after ${elapsed()}`);
  process.exitCode = timedOut ? 124 : (code ?? (128 + (require('node:os').constants.signals[signal] ?? 0)));
});
