#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

check() {
    local expected=$1 status=0
    shift
    "$BIN" "$@" > "$TMP/output" 2> "$TMP/errors" || status=$?
    if [ "$status" -ne "$expected" ]; then
        cat "$TMP/output" "$TMP/errors"
        echo "Expected exit $expected, got $status: $*" >&2
        exit 1
    fi
    if [ "$expected" -eq 2 ]; then
        test -s "$TMP/errors"
    else
        test ! -s "$TMP/errors"
    fi
}

printf '%s\n' \
    'export const used = 1, spare = 2;' \
    'const local = 3; export { local as other };' \
    'export default function () {}' > "$TMP/a.ts"
printf '%s\n' 'export { used as forwarded } from "./a.ts";' > "$TMP/barrel.ts"
printf '%s\n' 'export class Extra {}' > "$TMP/z.ts"
printf '%s\n' \
    'import value, { forwarded as alias } from "./barrel.ts";' \
    'console.log(alias, value); export const publicApi = 1;' > "$TMP/main.ts"
# A public barrel adds a second explicit re-export without exposing other names.
printf '%s\n' 'export { default } from "./a.ts";' >> "$TMP/barrel.ts"
printf '%s\n' '{"files":[{"path":"z.ts","internal":true},{"path":"main.ts"},{"path":"a.ts","internal":true},{"path":"barrel.ts"}]}' > "$TMP/project.json"
printf '%s\n' '{"files":[{"path":"barrel.ts"},{"path":"a.ts","internal":true},{"path":"main.ts"},{"path":"z.ts","internal":true}]}' > "$TMP/reversed.json"
printf '%s\n' \
    "a.ts:1:24: error(no-unused-exports): Export 'spare' is unused." \
    "a.ts:2:36: error(no-unused-exports): Export 'other' is unused." \
    "z.ts:1:14: error(no-unused-exports): Export 'Extra' is unused." > "$TMP/expected"
check 1 --unused-exports="$TMP/project.json"
diff -u "$TMP/expected" "$TMP/output"
check 1 --unused-exports="$TMP/reversed.json"
diff -u "$TMP/expected" "$TMP/output"

printf '%s\n' 'export * from "./cycle.ts";' >> "$TMP/barrel.ts"
printf '%s\n' 'export * from "./barrel.ts";' 'export * from "./z.ts";' > "$TMP/cycle.ts"
printf '%s\n' '{"files":[{"path":"z.ts","internal":true},{"path":"main.ts"},{"path":"a.ts","internal":true},{"path":"barrel.ts"},{"path":"cycle.ts","internal":true}]}' > "$TMP/project.json"
check 1 --unused-exports="$TMP/project.json"
sed '/^z\.ts:/d' "$TMP/expected" > "$TMP/expected-cycle"
diff -u "$TMP/expected-cycle" "$TMP/output"
printf '%s\n' 'import * as helpers from "./a.ts"; console.log(helpers);' >> "$TMP/main.ts"
check 0 --unused-exports="$TMP/project.json"
test ! -s "$TMP/output"

# Even one opaque reference in a public file can hide a use of an internal export.
for source in \
    'import "./missing.ts";' \
    'export * from "../outside.ts";' \
    'import { spare } from "@alias/a";' \
    'void import("./a.ts");' \
    'type T = typeof import("./a.ts").spare;' \
    'const { spare } = require("./a.ts");' \
    'import spare = require("./a.ts");' \
    '/** @type {typeof import("./a.ts").spare} */ const x = 2;' \
    'const = ;'
do
    printf '%s\n' "$source" > "$TMP/main.ts"
    check 0 --unused-exports="$TMP/project.json"
    test ! -s "$TMP/output"
done

check 2 --unused-exports="$TMP/project.json" --lint
check 2 --unused-exports="$TMP/missing.json"
printf '%s\n' '{"files":[{"path":"missing.ts","internal":true}]}' > "$TMP/missing-file.json"
check 2 --unused-exports="$TMP/missing-file.json"
printf '%s\n' '{"files":[{"path":"a.ts"},{"path":"./a.ts","internal":true}]}' > "$TMP/duplicate.json"
check 2 --unused-exports="$TMP/duplicate.json"
printf '%s\n' '{"files":[{"path":"../outside.ts","internal":true}]}' > "$TMP/outside.json"
check 2 --unused-exports="$TMP/outside.json"
