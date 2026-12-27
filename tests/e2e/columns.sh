#!/bin/bash
# Columns count UTF-16 code units, as ESLint counts them, on every output path.
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
printf '[e2e %s] preparing fixtures\n' "${0##*/}" >&3
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/lint"

# The expected line:column pairs are ESLint's.
printf '\357\273\277"é€😀"; debugger;\r\n\t"😀"; debugger;\n' > "$TMP/lint/a.js"
long=$(printf '😀%.0s' {1..200})
printf '"%s"; debugger;\n' "$long" > "$TMP/lint/long.js"
printf '"😀"; var = 1;\n' > "$TMP/parse.js"

lint() {
    run_e2e "$BIN" --lint --no-config --rule=no-debugger "$@" > "$TMP/output" 2>&1 || true
}
expect() {
    if ! grep -qF -- "$1" "$TMP/output"; then
        cat "$TMP/output"
        echo "Expected output to contain: $1" >&2
        exit 1
    fi
}

# One file and a directory take different paths through the CLI.
for target in "$TMP/lint/a.js" "$TMP/lint"; do
    lint "$target"
    expect 'a.js:1:9:'
    expect 'a.js:2:8:'
    lint --format=json "$target"
    expect '"line":1,"column":9,'
    expect '"line":2,"column":8,'
done
lint "$TMP/lint"
expect 'long.js:1:405:'

lint "$TMP/parse.js"
expect 'parse.js:1:11:'
run_e2e "$BIN" "$TMP/parse.js" > "$TMP/output" 2>&1 || true
expect 'parse.js:1:11:'

printf 'export const a = "😀", b = 2;\n' > "$TMP/lib.js"
printf 'import { a } from "./lib.js"; console.log(a);\n' > "$TMP/main.js"
printf '{"files":[{"path":"main.js"},{"path":"lib.js","internal":true}]}' > "$TMP/project.json"
run_e2e "$BIN" --unused-exports="$TMP/project.json" > "$TMP/output" 2>&1 || true
expect 'lib.js:1:24:'

echo "ok: columns count UTF-16 code units"
