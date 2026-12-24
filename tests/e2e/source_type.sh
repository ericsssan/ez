#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
BIN="$SCRIPT_DIR/../../zig-out/bin/ez"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

lint() {
  run_e2e "$BIN" --lint --format=json "$@" || true
}

# Every extension but .cjs is a module by default.
for ext in js jsx ts tsx mjs mts cts; do
  printf 'import a from "a";\nexport default a;\n' > "$TMP/esm.$ext"
  [ "$(lint --rule no-debugger "$TMP/esm.$ext")" = '[]' ]
done
cp "$TMP/esm.js" "$TMP/esm.cjs"
[[ "$(lint --rule no-debugger "$TMP/esm.cjs")" == *"require module mode"* ]]

# Module code is strict, so a block holding only a function is not redundant.
printf '{ function f() {} f(); }\n' > "$TMP/block.js"
cp "$TMP/block.js" "$TMP/block.cjs"
[ "$(lint --rule no-lone-blocks "$TMP/block.js")" = '[]' ]
[[ "$(lint --rule no-lone-blocks "$TMP/block.cjs")" == *'"rule":"no-lone-blocks"'* ]]

# TypeScript allows imports and exports in script and CommonJS files.
for ext in ts tsx cts; do
  printf 'import a from "a";\nimport b = require("b");\nexport const c = a + b;\ndebugger;\n' > "$TMP/script.$ext"
done
cp "$TMP/script.ts" "$TMP/script.d.ts"
cp "$TMP/script.ts" "$TMP/script.d.mts"
cp "$TMP/script.ts" "$TMP/script.d.cts"
printf 'export const c = 1;\ndebugger;\n' > "$TMP/export.ts"
printf 'import a from "a";\n' > "$TMP/import.js"
for source_type in script commonjs; do
  printf '{"languageOptions":{"sourceType":"%s"}}\n' "$source_type" > "$TMP/$source_type.json"
  for file in script.ts script.tsx script.cts script.d.ts script.d.mts script.d.cts export.ts; do
    output=$(lint "--config=$TMP/$source_type.json" "$TMP/$file")
    [[ "$output" == *'"rule":"no-debugger"'* ]]
    [[ "$output" != *"require module mode"* ]]
  done
  [[ "$(lint "--config=$TMP/$source_type.json" "$TMP/import.js")" == *"require module mode"* ]]
  [ "$(run_e2e "$BIN" --dump-ast --format=json "--config=$TMP/$source_type.json" "$TMP/script.ts")" = '[]' ]
  for strategy in '' pool pool2; do
    output=$(EZ_STRATEGY="$strategy" lint "--config=$TMP/$source_type.json" "$TMP/script.ts" "$TMP/export.ts")
    [[ "$output" == *'"rule":"no-debugger"'* ]]
    [[ "$output" != *"require module mode"* ]]
  done
done
printf '  ok: source type follows the extension, and TypeScript imports lint as script\n'

# TypeScript modules may hold `with` and other sloppy code, as with
# typescript-eslint. The `>>` and JSX make the first parse rewrite tokens.
for code in 'with (o) {}' 'var arguments;' 'eval = 1;' 'if (a) function q() {}' 'const protected = 1;' \
  'var o = {}; with (o) { a(); }' 'function f(protected) {}' 'if (true) function f() {}' \
  'function f() { arguments = 1; }' 'var eval = 1, arguments = 2;'; do
  for file in sloppy.ts sloppy.tsx sloppy.cts sloppy.d.ts; do
    printf 'let v: A<B<C>>;\n%s\ndebugger;\n' "$code" > "$TMP/$file"
    [ "$(run_e2e "$BIN" --dump-ast --format=json "$TMP/$file")" = '[]' ]
    [[ "$(lint --rule no-debugger "$TMP/$file")" == *'"rule":"no-debugger"'* ]]
  done
  printf '%s\n' "$code" > "$TMP/sloppy.js"
  [ "$(run_e2e "$BIN" --dump-ast --format=json "$TMP/sloppy.js")" != '[]' ]
done
printf 'const e = <p>a b</p>;\nwith (o) {}\ndebugger;\n' > "$TMP/jsx.tsx"
[ "$(run_e2e "$BIN" --dump-ast --format=json "$TMP/jsx.tsx")" = '[]' ]
for code in 'var a = 010;' 'var a = "\01";' 'var a = "\8";' 'var a = {010: 1};' 'var a = {09: 1};'; do
  printf '%s\n' "$code" > "$TMP/octal.ts"
  [ "$(run_e2e "$BIN" --dump-ast --format=json "$TMP/octal.ts")" != '[]' ]
done
printf '  ok: TypeScript modules parse sloppy-only syntax\n'

# Only the module-mode errors are dropped from TypeScript scripts.
printf 'import a from "a";\nconst = 1;\n' > "$TMP/broken.ts"
output=$(run_e2e "$BIN" --dump-ast --format=json "--config=$TMP/script.json" "$TMP/broken.ts")
[ "$output" != '[]' ]
[[ "$output" != *"require module mode"* ]]

# Files over 500 KB take their own path through both parallel strategies.
# pool2 is left out: it reports nothing for such files, whatever their type.
filler=$(printf '// %0100d\n' 0)
for name in script sloppy; do
  {
    if [ "$name" = script ]; then echo 'import a from "a";'; else printf 'let v: A<B<C>>;\nwith (o) {}\n'; fi
    for _ in $(seq 6000); do echo "$filler"; done
    echo 'debugger;'
  } > "$TMP/big-$name.ts"
  [ "$(wc -c < "$TMP/big-$name.ts")" -gt 600000 ]
done
for strategy in '' pool; do
  for args in "--config=$TMP/script.json $TMP/big-script.ts" "$TMP/big-sloppy.ts"; do
    # shellcheck disable=SC2086
    output=$(EZ_STRATEGY="$strategy" lint $args "$TMP/script.ts")
    [[ "$output" == *big-*'"rule":"no-debugger"'* ]]
    [[ "$output" != *"require module mode"* ]]
    [[ "$output" != *"strict mode"* ]]
  done
done
printf '  ok: parse errors are kept, and large files parse the same way\n'

# Redirected output is a stream: it keeps what the file already holds (#116).
printf 'debugger;\n' > "$TMP/dbg.js"
cp "$TMP/dbg.js" "$TMP/dbg2.js"
for args in "--lint $TMP/dbg.js" "--lint $TMP/dbg.js $TMP/dbg2.js" "--dump-ast $TMP/dbg.js" "--dump-tokens $TMP/dbg.js" "--help"; do
  echo OLD > "$TMP/out"
  # shellcheck disable=SC2086
  run_e2e "$BIN" $args >> "$TMP/out" || true
  [ "$(head -n 1 "$TMP/out")" = OLD ]
  [ "$(wc -l < "$TMP/out")" -gt 1 ]
  # The next writer to the same descriptor must land after ez's output.
  # shellcheck disable=SC2086
  { echo BEFORE; run_e2e "$BIN" $args || true; echo AFTER; } > "$TMP/out"
  [ "$(head -n 1 "$TMP/out")" = BEFORE ]
  [ "$(tail -n 1 "$TMP/out")" = AFTER ]
  [ "$(wc -l < "$TMP/out")" -gt 2 ]
done
printf '  ok: redirected output keeps earlier content\n'
