#!/bin/bash
# ── End-to-end CLI tests ──────────────────────────────────────
# Tests the actual `ez` binary with real files.
# Run: ./tests/e2e/run.sh (after `zig build`)

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
PROJECT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="$PROJECT_DIR/zig-out/bin/ez"
FIXTURES="$SCRIPT_DIR/fixtures"
PASS=0
FAIL=0

if [ ! -f "$BIN" ]; then
  echo "ERROR: ez binary not found at $BIN"
  echo "Run 'zig build' first."
  exit 1
fi

pass() { PASS=$((PASS + 1)); echo "  ok: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

# ── Setup fixtures ──────────────────────────────────────────

printf '[e2e run.sh] preparing fixtures in %s\n' "$FIXTURES" >&3
mkdir -p "$FIXTURES"

cat > "$FIXTURES/clean.js" << 'EOF'
function greet(name) {
    return `Hello, ${name}!`;
}
greet("hello");
EOF

cat > "$FIXTURES/has_errors.js" << 'EOF'
debugger;
var x = 1;
eval('code');
EOF

cat > "$FIXTURES/test.ts" << 'EOF'
interface Foo {
    bar: string;
}
const x: Foo = { bar: "hello" };
console.log(x);
EOF

mkdir -p "$FIXTURES/project"
cat > "$FIXTURES/project/a.js" << 'EOF'
let x = 1;
console.log(x);
EOF
cat > "$FIXTURES/project/b.js" << 'EOF'
debugger;
EOF

bash "$SCRIPT_DIR/lint_exit.sh"
bash "$SCRIPT_DIR/config_patterns.sh"
bash "$SCRIPT_DIR/find_files.sh"
bash "$SCRIPT_DIR/commonjs_return.sh"
bash "$SCRIPT_DIR/commonjs_globals.sh"
bash "$SCRIPT_DIR/source_type.sh"
bash "$SCRIPT_DIR/async_type_references.sh"
run_e2e node "$SCRIPT_DIR/json_diagnostics.cjs" "$BIN"
bash "$SCRIPT_DIR/unused_exports.sh"
bash "$SCRIPT_DIR/printed_names.sh"
bash "$SCRIPT_DIR/columns.sh"
bash "$SCRIPT_DIR/no_unused_vars.sh"

echo "E2E CLI tests"
echo ""

# ── Help ────────────────────────────────────────────────────

echo "Help flag:"
if run_e2e "$BIN" --help 2>&1 | grep -q "Usage:"; then
  pass "--help shows usage"
else
  fail "--help should show usage"
fi

# ── Dump AST ────────────────────────────────────────────────

echo ""
echo "Dump AST (default mode):"
if run_e2e "$BIN" "$FIXTURES/clean.js" > /dev/null 2>&1; then
  pass "dump-ast on clean file"
else
  fail "dump-ast should succeed on clean file"
fi

# ── Dump tokens ─────────────────────────────────────────────

echo ""
echo "Dump tokens:"
OUTPUT=$(run_e2e "$BIN" --dump-tokens "$FIXTURES/clean.js" 2>&1)
if echo "$OUTPUT" | grep -q "identifier"; then
  pass "--dump-tokens shows token types"
else
  fail "--dump-tokens should show token types"
fi

# ── Lint mode: clean file ───────────────────────────────────

echo ""
echo "Lint mode:"
if run_e2e "$BIN" --lint "$FIXTURES/clean.js" 2>&1; then
  pass "--lint on clean file exits 0"
else
  fail "--lint on clean file should exit 0"
fi

# ── Lint mode: file with errors ─────────────────────────────

if ! run_e2e "$BIN" --lint "$FIXTURES/has_errors.js" > /dev/null 2>&1; then
  pass "--lint on error file exits non-zero"
else
  fail "--lint on error file should exit non-zero"
fi

OUTPUT=$(run_e2e "$BIN" --lint "$FIXTURES/has_errors.js" 2>&1 || true)
if echo "$OUTPUT" | grep -q "no-debugger"; then
  pass "--lint output contains rule name"
else
  fail "--lint output should contain rule name"
fi

# ── Lint mode: directory ────────────────────────────────────

echo ""
echo "Directory mode:"
OUTPUT=$(run_e2e "$BIN" --lint "$FIXTURES/project" 2>&1 || true)
if echo "$OUTPUT" | grep -q "b.js"; then
  pass "--lint directory finds files"
else
  fail "--lint directory should discover .js files"
fi

# ── Lint mode: TypeScript ───────────────────────────────────

echo ""
echo "TypeScript:"
TS_TMP=$(mktemp -d)
trap 'rm -rf "$TS_TMP"' EXIT
TS_STATUS=0
OUTPUT=$(run_e2e "$BIN" --lint "$FIXTURES/test.ts" 2> "$TS_TMP/stderr") || TS_STATUS=$?
cat "$TS_TMP/stderr" >&2
printf '%s\n' "$OUTPUT"
if [ "$TS_STATUS" -ne 0 ]; then
  fail "--lint on .ts file should exit 0 (got $TS_STATUS)"
elif grep -Eq '^error\(SafeAllocator\): leaked' "$TS_TMP/stderr"; then
  fail "--lint on .ts file should release its diagnostic allocations"
elif printf '%s\n' "$OUTPUT" | grep -Fq 'warning: Unexpected console statement. (no-console)'; then
  pass "--lint on .ts file prints a no-console warning and exits 0"
else
  fail "--lint on .ts file should print a no-console warning"
fi

# ── Lint mode: JSON output ──────────────────────────────────

echo ""
echo "JSON output:"
# Each check parses the output and asserts on its shape: an array of
# diagnostics carrying file, line, column, severity and rule.
json_check() {
  run_e2e node -e '
    const data = JSON.parse(require("fs").readFileSync(0, "utf8"));
    const want = process.argv[1];
    if (!Array.isArray(data)) process.exit(1);
    if (want === "empty") process.exit(data.length === 0 ? 0 : 1);
    const hit = data.find(d => d.rule === want);
    process.exit(hit && hit.line > 0 && hit.column > 0 && hit.file ? 0 : 1);
  ' "$1"
}
if run_e2e "$BIN" --lint --format=json "$FIXTURES/has_errors.js" 2>/dev/null | json_check no-debugger; then
  pass "--lint --format=json on a file prints a JSON array"
else
  fail "--lint --format=json on a file should print a JSON array"
fi
if run_e2e "$BIN" --lint --format=json "$FIXTURES/project" 2>/dev/null | json_check no-debugger; then
  pass "--lint --format=json on a directory prints a JSON array"
else
  fail "--lint --format=json on a directory should print a JSON array"
fi
if run_e2e "$BIN" --lint --format=json --rule no-debugger "$FIXTURES/clean.js" 2>/dev/null | json_check empty; then
  pass "--lint --format=json with no diagnostics prints []"
else
  fail "--lint --format=json with no diagnostics should print []"
fi

MISSING_TMP=$(mktemp -d)
trap 'rm -rf "$TS_TMP" "$MISSING_TMP"' EXIT
MISSING_FILE="$MISSING_TMP/missing.js"
STATUS=0
run_e2e "$BIN" --lint --format=json "$MISSING_FILE" > "$MISSING_TMP/stdout" 2> "$MISSING_TMP/stderr" || STATUS=$?
if [ "$STATUS" -eq 2 ] && [ ! -s "$MISSING_TMP/stderr" ] && run_e2e node -e '
  const d = JSON.parse(require("fs").readFileSync(0, "utf8"));
  require("node:assert/strict").deepStrictEqual(d, [{
    file: process.argv[1],
    line: null,
    column: null,
    severity: "error",
    rule: null,
    message: "could not read file",
  }]);
' "$MISSING_FILE" < "$MISSING_TMP/stdout"; then
  pass "--lint --format=json on a missing file prints the error as JSON and exits 2"
else
  cat "$MISSING_TMP/stdout" "$MISSING_TMP/stderr"
  fail "--lint --format=json on a missing file should print the error as JSON and exit 2 (got $STATUS)"
fi

# ── Unknown option ──────────────────────────────────────────

echo ""
echo "Error handling:"
if ! run_e2e "$BIN" --invalid-flag > /dev/null 2>&1; then
  pass "unknown option exits non-zero"
else
  fail "unknown option should exit non-zero"
fi

# ── No arguments ────────────────────────────────────────────

if run_e2e "$BIN" 2>&1 | grep -q "Usage:"; then
  pass "no args shows usage"
else
  fail "no args should show usage"
fi

# ── Summary ─────────────────────────────────────────────────

echo ""
TOTAL=$((PASS + FAIL))
echo "$TOTAL tests: $PASS passed, $FAIL failed"
exit $FAIL
