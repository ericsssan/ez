#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
BIN="$SCRIPT_DIR/../../zig-out/bin/ez"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

printf '%s\n' 'require; module; exports; global; __dirname; __filename;' > "$TMP/a.cjs"
cp "$TMP/a.cjs" "$TMP/a.js"
printf '%s\n' '{"rules":{"no-undef":"error"}}' > "$TMP/default.json"
printf '%s\n' '{"languageOptions":{"sourceType":"commonjs"},"rules":{"no-undef":"error"}}' > "$TMP/commonjs.json"
printf '%s\n' '{"languageOptions":{"sourceType":"script"},"rules":{"no-undef":"error"}}' > "$TMP/script.json"
printf '%s\n' '{"languageOptions":{"globals":{"require":"off"}},"rules":{"no-undef":"error"}}' > "$TMP/off.json"

# Columns reported for a config and files, on one line.
columns() {
  local config=$1
  shift
  run_e2e "$BIN" --lint "--config=$TMP/$config.json" --format=json "$@" |
    grep -o '"column":[0-9]*' | cut -d: -f2 | tr '\n' ' ' || true
}

node_only='35 46 '
all='1 10 18 27 35 46 '
[ "$(columns default "$TMP/a.cjs")" = "$node_only" ]
[ "$(columns default "$TMP/a.js")" = "$all" ]
[ "$(columns commonjs "$TMP/a.js")" = "$node_only" ]
[ "$(columns script "$TMP/a.cjs")" = "$all" ]
[ "$(columns off "$TMP/a.cjs")" = "1 $node_only" ]
# Several files are linted by the parallel runner.
cp "$TMP/a.cjs" "$TMP/b.cjs"
[ "$(columns default "$TMP/a.cjs" "$TMP/b.cjs")" = "$node_only$node_only" ]

# A comment overrides the config; text in a string is not a comment.
printf '%s\n' '/* global require */ require;' > "$TMP/directive.cjs"
[ "$(columns off "$TMP/directive.cjs")" = '' ]
printf '%s\n' '"/* global __dirname */"; __dirname;' > "$TMP/string.cjs"
[ "$(columns default "$TMP/string.cjs")" = '27 ' ]

# `exports` is the only writable CommonJS global.
printf '%s\n' 'require = 1; module = 1; exports = 1; global = 1;' > "$TMP/write.cjs"
printf '%s\n' '{"rules":{"no-global-assign":"error"}}' > "$TMP/assign.json"
[ "$(columns assign "$TMP/write.cjs")" = '1 14 39 ' ]
# Writes to local bindings of the same names are not global writes.
printf '%s\n' 'let module = 2; module = 3; function f(require) { require = 1; } var global; global = 1;' > "$TMP/local.cjs"
if run_e2e "$BIN" --lint "--config=$TMP/assign.json" --format=json "$TMP/local.cjs" |
  grep -q '"rule":"no-global-assign"'; then
  exit 1
fi

printf '  ok: CommonJS globals follow the source type\n'
