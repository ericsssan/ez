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
mkdir "$TMP/modules"
printf 'export const count: number = 1;\n' > "$TMP/modules/count.module.ts"
printf 'import { count } from "./count.module.ts";\nexport const next = count + 1;\n' > "$TMP/modules/next.module.ts"
printf 'export const label: string = "module";\n' > "$TMP/modules/label.mts"
printf '<!-- script comment\nconsole.log("script");\n' > "$TMP/modules/script.js"
module_files=("$TMP/modules/"*)
# Identical source in module mode must leave the HTML opener visible to the parser.
cp "$TMP/modules/script.js" "$TMP/html-comment.mjs"
check_clean() {
  check 0 --rule=no-debugger --format=json "$@"
  if [ "$(cat "$TMP/output")" != '[]' ]; then
    cat "$TMP/output"
    echo "Expected no diagnostics for: $*"
    exit 1
  fi
}
for file in "${module_files[@]}"; do
  check_clean "$file"
done
for strategy in '' pool pool2; do
  EZ_STRATEGY="$strategy" check_clean "${module_files[@]}"
  EZ_STRATEGY="$strategy" check_clean "$TMP/modules"
  EZ_STRATEGY="$strategy" check 1 --rule=no-debugger --format=json \
    "$TMP/modules/script.js" "$TMP/html-comment.mjs"
  if ! grep -q 'html-comment\.mjs","line":1,"column":1,"severity":"error","rule":null,"message":"Expected expression"' "$TMP/output"; then
    cat "$TMP/output"
    echo "Expected a parse error at the HTML comment opener (EZ_STRATEGY=$strategy)"
    exit 1
  fi
  if grep -q 'script\.js"' "$TMP/output"; then
    cat "$TMP/output"
    echo "Expected no diagnostics for script.js (EZ_STRATEGY=$strategy)"
    exit 1
  fi
done
# The pools' staged readers use the Darwin AIO layout above 500 KiB.
if [ "$(uname -s)" = Darwin ]; then
  printf '/*%524288s*/\nexport const size: number = 1;\n' '' > "$TMP/large.module.ts"
  for strategy in pool pool2; do
    EZ_STRATEGY="$strategy" check_clean "$TMP/large.module.ts" "$TMP/modules/count.module.ts"
  done
fi
"$BIN" --dump-ast --format=json --experimental-decorators "$TMP/decorators/class.ts" > "$TMP/output"
test "$(tr -d '[:space:]' < "$TMP/output")" = "[]"
actual=0
"$BIN" --dump-ast --bogus > "$TMP/output" 2>&1 || actual=$?
test "$actual" -eq 1
grep -q 'Unknown option' "$TMP/output"
echo 'Native lint exit tests passed'
