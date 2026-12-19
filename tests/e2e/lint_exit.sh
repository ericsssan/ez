#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
printf 'debugger;\n' > "$TMP/warning.js"
printf 'const x = 1; console.log(x);\n' > "$TMP/valid.js"
mkdir "$TMP/warnings" "$TMP/errors"
printf 'debugger;\n' > "$TMP/warnings/a.js"
printf 'debugger;\n' > "$TMP/errors/a.js"
printf '{"rules":{"no-debugger":"error"}}' > "$TMP/error.json"
mkdir "$TMP/decorators"
printf 'class C { constructor(@Inject() value: unknown) { debugger; } }\n' > "$TMP/decorators/class.ts"
printf '{ not json' > "$TMP/bad.json"
check() {
  local expected=$1
  shift
  local actual=0
  "$BIN" --lint "$@" > "$TMP/output" 2>&1 || actual=$?
  if [ "$actual" -ne "$expected" ]; then
    cat "$TMP/output"
    echo "Expected $expected, got $actual: $*"
    exit 1
  fi
  if [ "$expected" -eq 2 ]; then test -s "$TMP/output"; fi
}
check 2 --rule=no-such-rule "$TMP/valid.js"
check 2 "$TMP/missing/"
check 2 "$TMP/missing.js"
check 2 --config="$TMP/missing.json" "$TMP/valid.js"
check 2 --config="$TMP/bad.json" "$TMP/valid.js"
check 2 --config="$TMP/error.json" --rule=no-debugger "$TMP/valid.js"
grep -q 'cannot be combined' "$TMP/output"
check 2 --config="$TMP/error.json" --no-config "$TMP/valid.js"
grep -q 'cannot be combined' "$TMP/output"
check 2 --rule
check 2 --config
check 2 --rule= "$TMP/valid.js"
check 2 --config= "$TMP/valid.js"
check 0 --rule=no-debugger "$TMP/warning.js"
grep -q 'warning(no-debugger)' "$TMP/output"
check 0 --rule=no-debugger "$TMP/warnings"
grep -q 'warning(no-debugger)' "$TMP/output"
check 1 --config="$TMP/error.json" "$TMP/errors/a.js"
check 1 --config="$TMP/error.json" "$TMP/errors"
check 0 --no-config "$TMP/valid.js"
for target in "$TMP/decorators/class.ts" "$TMP/decorators"; do
  "$BIN" --lint --rule=no-debugger --format=json "$target" > "$TMP/output" || test "$?" -eq 1
  grep -q 'Decorators are not valid here' "$TMP/output"
  check 0 --rule=no-debugger --format=json --experimental-decorators "$target"
  grep -Eq '"rule"[[:space:]]*:[[:space:]]*"no-debugger"' "$TMP/output"
  if grep -Eq '"rule"[[:space:]]*:[[:space:]]*null' "$TMP/output"; then
    cat "$TMP/output"
    exit 1
  fi
done
"$BIN" --dump-ast --format=json --experimental-decorators "$TMP/decorators/class.ts" > "$TMP/output"
test "$(tr -d '[:space:]' < "$TMP/output")" = "[]"
actual=0
"$BIN" --dump-ast --bogus > "$TMP/output" 2>&1 || actual=$?
test "$actual" -eq 1
grep -q 'Unknown option' "$TMP/output"
echo 'Native lint exit tests passed'
