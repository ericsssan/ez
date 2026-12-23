#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
BIN="$SCRIPT_DIR/../../zig-out/bin/ez"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

printf 'return;\n' > "$TMP/plain.js"
cp "$TMP/plain.js" "$TMP/plain.mjs"
cp "$TMP/plain.js" "$TMP/plain.cjs"
printf '%s\n' '{"languageOptions":{"sourceType":"commonjs"}}' > "$TMP/commonjs.json"
printf '%s\n' '{"languageOptions":{"parserOptions":{"sourceType":"commonjs"}}}' > "$TMP/nested.json"
printf '%s\n' '{"languageOptions":{"sourceType":"script"}}' > "$TMP/script.json"
printf '%s\n' '{"languageOptions":{"sourceType":"module","parserOptions":{"sourceType":"commonjs"}}}' > "$TMP/module.json"
printf '%s\n' '{"languageOptions":{"sourceType":"script","parserOptions":{"ecmaFeatures":{"globalReturn":true}}}}' > "$TMP/global-return.json"

check_return() {
  local expected=$1
  shift
  local output
  output=$(run_e2e "$BIN" --format=json "$@") || [ "$expected" = reject ]
  if [ "$expected" = accept ]; then
    [ "$output" = '[]' ]
  else
    [[ "$output" == *"outside of function"* ]]
    for arg in "$@"; do
      case "$arg" in
        *.js|*.mjs|*.cjs) [[ "$output" == *"$arg"* ]] ;;
      esac
    done
  fi
}

for mode in --dump-ast --lint; do
  check_return accept "$mode" "$TMP/plain.cjs"
  for config in commonjs global-return; do
    check_return accept "$mode" "--config=$TMP/$config.json" "$TMP/plain.js"
  done
  check_return reject "$mode" "--config=$TMP/nested.json" "$TMP/plain.js"
  check_return reject "$mode" "--config=$TMP/nested.json" "$TMP/plain.mjs"
  check_return accept "$mode" "--config=$TMP/nested.json" "$TMP/plain.cjs"
  for config in script module; do
    check_return reject "$mode" "--config=$TMP/$config.json" "$TMP/plain.cjs"
  done
done

check_return accept --lint "--config=$TMP/commonjs.json" "$TMP/plain.js" "$TMP/plain.mjs"
check_return reject --lint "$TMP/plain.js" "$TMP/plain.mjs"

exit_code=0
run_e2e "$BIN" --dump-ast "--config=$TMP/missing.json" "$TMP/plain.js" > "$TMP/out" 2> "$TMP/err" || exit_code=$?
[ "$exit_code" -eq 2 ]
grep -Fq "$TMP/missing.json" "$TMP/err"

for source in 'class K {} K;' 'function f() { class K {} K; } f();' '{ class K {} K; }'; do
  printf '%s\n' "$source" > "$TMP/class.cjs"
  [ "$(run_e2e "$BIN" --lint --rule no-shadow --format=json "$TMP/class.cjs")" = '[]' ]
done
printf '%s\n' 'class K {} { class K {} K; } K;' > "$TMP/class.cjs"
output=$(run_e2e "$BIN" --lint --rule no-shadow --format=json "$TMP/class.cjs")
[[ "$output" == *'"rule":"no-shadow"'* ]]

# The pools' staged readers use the Darwin AIO layout above 500 KiB.
if [ "$(uname -s)" = Darwin ]; then
  # Cross the pool's large-file threshold to exercise its separate parser stage.
  {
    printf '/*'
    head -c 520000 /dev/zero | tr '\000' x
    printf '*/\nreturn;\n'
  } > "$TMP/big.js"
  for strategy in pool pool2; do
    (
      export EZ_STRATEGY="$strategy"
      check_return accept --lint "--config=$TMP/commonjs.json" "$TMP/plain.js" "$TMP/big.js"
      check_return reject --lint "--config=$TMP/script.json" "$TMP/plain.js" "$TMP/big.js"
      check_return reject --lint "--config=$TMP/module.json" "$TMP/plain.js" "$TMP/big.js"
    )
  done
fi
printf '  ok: native AST dump, single-file lint, and all batch strategies honor CommonJS returns\n'
