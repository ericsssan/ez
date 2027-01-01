#!/bin/bash
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
printf '[e2e %s] preparing fixtures\n' "${0##*/}" >&3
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
  run_e2e "$BIN" --lint "$@" > "$TMP/output" 2>&1 || actual=$?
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
grep -Fq "warning: Unexpected 'debugger' statement. (no-debugger)" "$TMP/output"
check 0 --rule=no-debugger "$TMP/warnings"
grep -Fq "warning: Unexpected 'debugger' statement. (no-debugger)" "$TMP/output"
check 1 --config="$TMP/error.json" "$TMP/errors/a.js"
check 1 --config="$TMP/error.json" "$TMP/errors"
check 0 --no-config "$TMP/valid.js"
# A file that does not parse fails the run, alone or in a directory.
mkdir "$TMP/broken"
printf 'let = = ;\n' > "$TMP/broken/a.js"
for target in "$TMP/broken/a.js" "$TMP/broken"; do
  check 1 --rule=no-debugger "$target"
  grep -q 'a\.js:1:.*: error: ' "$TMP/output"
  check 1 --rule=no-debugger --format=json "$target"
  grep -q '"severity":"error","rule":null' "$TMP/output"
done
# A warning from the parser does not, unless another file has an error.
mkdir "$TMP/legacy"
printf 'module Foo { export const x = 1; }\n' > "$TMP/legacy/legacy.ts"
legacy_status() {
  local expected=$1 summary=$2
  shift 2
  check "$expected" --rule=no-debugger "$@"
  grep -q 'legacy\.ts:1:8: warning: ' "$TMP/output"
  if [ -n "$summary" ]; then grep -Fxq "$summary" "$TMP/output"; fi
  check "$expected" --rule=no-debugger --format=json "$@"
  grep -q 'legacy\.ts","line":1,"column":8,"severity":"warning","rule":null' "$TMP/output"
}
for strategy in '' pool pool2; do
  export EZ_STRATEGY="$strategy"
  legacy_status 0 '' "$TMP/legacy/legacy.ts"
  legacy_status 0 '1 problem (0 errors, 1 warning)' "$TMP/legacy"
  legacy_status 0 '1 problem (0 errors, 1 warning)' "$TMP/legacy/legacy.ts" "$TMP/valid.js"
  legacy_status 1 '2 problems (1 error, 1 warning)' "$TMP/legacy/legacy.ts" "$TMP/broken/a.js"
  cp "$TMP/broken/a.js" "$TMP/legacy/broken.js"
  legacy_status 1 '2 problems (1 error, 1 warning)' "$TMP/legacy"
  rm "$TMP/legacy/broken.js"
done
unset EZ_STRATEGY

printf '%s\n' 'function four(a,b,c,d) { return d; }' 'function five(a,b,c,d,e) { return e; }' \
  'function three(a,b,c) { return c; }' > "$TMP/max-params.js"
check_max_params() {
  local option=$1 expected_status=$2 expected_lines=$3
  printf '{"rules":{"max-params":["error",%s]}}\n' "$option" > "$TMP/ez.config.json"
  check "$expected_status" --config="$TMP/ez.config.json" --format=json "$TMP/max-params.js"
  local lines
  lines=$(sed -n 's/.*"line":\([0-9][0-9]*\),"column":1,"severity":"error","rule":"max-params".*/\1/p' "$TMP/output" | paste -sd, -)
  if [ "$lines" != "$expected_lines" ]; then
    cat "$TMP/output"
    echo "Expected max-params on lines [$expected_lines] with option $option"
    exit 1
  fi
}
for limit in 4.0 4e0; do
  check_max_params "$limit" 1 2
  check_max_params "{\"max\":$limit}" 1 2
  check_max_params "{\"maximum\":$limit}" 1 2
done
check_max_params '{"max":3.0,"maximum":4e0}' 1 2
check_max_params '{"max":4e0,"maximum":3.0}' 1 1,2
check_max_params '{"max":4e0,"maximum":0.0}' 1 2
check_max_params '{"maximum":0e0}' 0 ''
check_max_params 4.5 1 1,2
for limit in -4 -4.0 -4e0; do
  check_max_params "$limit" 1 1,2
  check_max_params "{\"max\":$limit}" 1 1,2
  check_max_params "{\"maximum\":$limit}" 1 1,2
done
check_max_params 0 1 1,2,3
check_max_params '{"max":0}' 1 1,2,3
check_max_params '{"maximum":0,"max":0}' 1 1,2,3
check_max_params '{"maximum":-4,"max":4}' 1 2
check_max_params '{"maximum":0,"max":-4}' 0 ''
check_max_params 4e10 0 ''

for target in "$TMP/decorators/class.ts" "$TMP/decorators"; do
  run_e2e "$BIN" --lint --rule=no-debugger --format=json "$target" > "$TMP/output" || test "$?" -eq 1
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
printf '<!-- script comment\nconsole.log("script");\n' > "$TMP/modules/script.cjs"
module_files=("$TMP/modules/"*)
# Identical source in module mode must leave the HTML opener visible to the parser.
cp "$TMP/modules/script.cjs" "$TMP/html-comment.mjs"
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
    "$TMP/modules/script.cjs" "$TMP/html-comment.mjs"
  if ! grep -q 'html-comment\.mjs","line":1,"column":1,"severity":"error","rule":null,"message":"Expected expression"' "$TMP/output"; then
    cat "$TMP/output"
    echo "Expected a parse error at the HTML comment opener (EZ_STRATEGY=$strategy)"
    exit 1
  fi
  if grep -q 'script\.cjs"' "$TMP/output"; then
    cat "$TMP/output"
    echo "Expected no diagnostics for script.cjs (EZ_STRATEGY=$strategy)"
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
# Files over 500 KiB report the same under every strategy. A directory keeps the
# run off the single-file path, which ignores EZ_STRATEGY.
filler=$(printf '/*%0100d*/' 0)
for name in violation broken; do
  mkdir "$TMP/large-$name"
  {
    for _ in $(seq 6000); do echo "$filler"; done
    if [ "$name" = violation ]; then echo 'debugger;'; else echo 'let = = ;'; fi
  } > "$TMP/large-$name/big.js"
  [ "$(wc -c < "$TMP/large-$name/big.js")" -gt 600000 ]
  expected=0
  [ "$name" = violation ] || expected=1
  for format in '' --format=json; do
    for strategy in '' pool pool2; do
      EZ_STRATEGY="$strategy" check "$expected" --rule=no-debugger $format "$TMP/large-$name"
      if [ -z "$strategy" ]; then
        cp "$TMP/output" "$TMP/default-output"
        grep -q 'big\.js.*6001' "$TMP/output"
      elif ! diff "$TMP/default-output" "$TMP/output"; then
        echo "EZ_STRATEGY=$strategy differs from the default on large-$name ${format}"
        exit 1
      fi
    done
  done
done
run_e2e "$BIN" --dump-ast --format=json --experimental-decorators "$TMP/decorators/class.ts" > "$TMP/output"
test "$(tr -d '[:space:]' < "$TMP/output")" = "[]"
actual=0
run_e2e "$BIN" --dump-ast --bogus > "$TMP/output" 2>&1 || actual=$?
test "$actual" -eq 1
grep -q 'Unknown option' "$TMP/output"
# `export {}` used to send this rule round a loop that never ended.
printf '<a></a>;export {};\n' > "$TMP/empty-export.tsx"
check 0 --rule=no-unsafe-declaration-merging "$TMP/empty-export.tsx"
printf 'interface A {}\nclass A {}\nexport { A };\n' > "$TMP/merged.module.ts"
check 1 --rule=no-unsafe-declaration-merging --format=json "$TMP/merged.module.ts"
test "$(grep -o 'no-unsafe-declaration-merging' "$TMP/output" | wc -l)" -eq 2
# The end position of an export list.
printf '<a></a>;export {}\nArray()\n' > "$TMP/export-list.tsx"
{ for _ in $(seq 100); do echo 'for(;;);'; done; printf 'export {}\nArray()\n'; } > "$TMP/export-list.ts"
for file in "$TMP/export-list.tsx" "$TMP/export-list.ts"; do
  check 0 --rule=no-array-constructor --format=json "$file"
  test "$(grep -o 'no-array-constructor' "$TMP/output" | wc -l)" -eq 1
done
printf 'export interface A {}\nexport class A {}\n' > "$TMP/exported.module.ts"
check 1 --rule=no-unsafe-declaration-merging --format=json "$TMP/exported.module.ts"
test "$(grep -o 'no-unsafe-declaration-merging' "$TMP/output" | wc -l)" -eq 2
# A config found automatically, or an entry in it, is never silently skipped.
# Configs are searched for from the folder of the first path.
mkdir "$TMP/found" "$TMP/compat"
printf 'debugger;\n' > "$TMP/found/a.js"
found_config() {
  local expected=$1 json=$2 message=$3
  printf '%s' "$json" > "$TMP/found/ez.config.json"
  check "$expected" "$TMP/found/a.js"
  if ! grep -Fq "$message" "$TMP/output" || ! grep -Fq 'found/ez.config.json' "$TMP/output"; then
    cat "$TMP/output"
    echo "Expected '$message' for config: $json"
    exit 1
  fi
}
found_config 2 '{ not json' 'invalid JSON at line 1'
found_config 2 '{"rules":{"no-debuger":"error"}}' "unknown rule 'no-debuger'"
found_config 2 '{"rules":{"no-debugger":"eror"}}' "invalid severity for rule 'no-debugger'"
found_config 0 '{"rules":{"callback-return":"error"}}' "rule 'callback-return' has no native version"
grep -Fq "warning: Unexpected 'debugger' statement. (no-debugger)" "$TMP/output"
# The same checks apply to --config, to a directory and to the AST dump.
printf '{"rules":{"no-debuger":"error"}}' > "$TMP/found/ez.config.json"
check 2 --config="$TMP/found/ez.config.json" "$TMP/found/a.js"
grep -q "unknown rule 'no-debuger'" "$TMP/output"
check 2 "$TMP/found/"
grep -q "unknown rule 'no-debuger'" "$TMP/output"
# The AST dump runs no rules, so it does not check their names.
run_e2e "$BIN" --dump-ast "$TMP/found/a.js" > "$TMP/output" 2>&1
# A broken link is not the same as no config.
rm "$TMP/found/ez.config.json"
ln -s missing.json "$TMP/found/ez.config.json"
check 2 "$TMP/found/a.js"
grep -q 'link target is missing' "$TMP/output"
# --no-config and --rule do not read the file.
check 0 --no-config "$TMP/found/a.js"
check 0 --rule=no-debugger "$TMP/found/a.js"
# A config that exists but cannot be read is not skipped either.
rm "$TMP/found/ez.config.json"
mkdir "$TMP/found/ez.config.json"
check 2 "$TMP/found/a.js"
grep -q 'cannot read the file' "$TMP/output"
# A config above the current folder, or in a folder named without a slash, is not
# searched for, so its include patterns cannot leave a run with nothing to lint.
mkdir -p "$TMP/proj/src"
printf '{"include":["src/**"]}' > "$TMP/proj/ez.config.json"
printf 'interface A {}\nexport type B = A;\n' > "$TMP/proj/src/a.ts"
(cd "$TMP/proj/src" && check 1 . && grep -q 'error(no-empty-interface)' "$TMP/output")
(cd "$TMP" && check 1 proj && grep -q 'error(no-empty-interface)' "$TMP/output")
# .eslintrc.json is read from the current folder.
(
  cd "$TMP/compat"
  printf 'debugger;\n' > a.js
  printf '{ not json' > .eslintrc.json
  check 2 --eslint-compat a.js
  printf '{"rules":{"no-debuger":"error"}}' > .eslintrc.json
  check 2 --eslint-compat a.js
  grep -q "unknown rule 'no-debuger'" "$TMP/output"
  printf '{"extends":"airbnb","rules":{"callback-return":"error","no-debugger":"error"}}' > .eslintrc.json
  check 1 --eslint-compat a.js
  grep -q "rule 'callback-return' has no native version" "$TMP/output"
  printf '{"rules":{"prefer-const":"error"}}' > .eslintrc.json
  check 0 --eslint-compat a.js
  grep -q "rule 'prefer-const' has no native version" "$TMP/output"
  printf '{"extends":"eslint:recomended"}' > .eslintrc.json
  check 2 --eslint-compat a.js
  grep -q "unknown preset 'eslint:recomended'" "$TMP/output"
  printf '\357\273\277// comment\n{"rules":{"no-debugger":"ERROR"}}' > .eslintrc.json
  check 1 --eslint-compat a.js
  printf 'export const a = {} === x;\n' > b.js
  printf '{"rules":{"no-constant-binary-expression":"error"}}' > .eslintrc.json
  check 1 --eslint-compat b.js
  grep -q 'error: .* (no-constant-binary-expression)$' "$TMP/output"
  rm .eslintrc.json
  ln -s missing.json .eslintrc.json
  check 2 --eslint-compat a.js
)
echo 'Native lint exit tests passed'
