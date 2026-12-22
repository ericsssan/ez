#!/bin/bash
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
printf '[e2e %s] preparing fixtures\n' "${0##*/}" >&3
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

check() {
    local expected=$1 status=0
    shift
    run_e2e "$BIN" "$@" > "$TMP/output" 2> "$TMP/errors" || status=$?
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

# Cached runs must match clean stdout, stderr, and status after each change.
mkdir "$TMP/cache"
CACHE="$TMP/cache/ez-unused-exports.cache"
CACHE_FLAG="--unused-exports-cache=$TMP/cache"
project="$TMP/cached-project.json"

parity() {
    local expected=$1 manifest=${2:-$project}
    check "$expected" --unused-exports="$manifest"
    cp "$TMP/output" "$TMP/clean-output"
    cp "$TMP/errors" "$TMP/clean-errors"
    check "$expected" "$CACHE_FLAG" --unused-exports="$manifest"
    diff -u "$TMP/clean-output" "$TMP/output"
    diff -u "$TMP/clean-errors" "$TMP/errors"
}

reuse() {
    # Writes replace the inode. A hit leaves the existing record in place.
    ln "$CACHE" "$TMP/record"
    parity "$@"
    test "$CACHE" -ef "$TMP/record"
    rm "$TMP/record"
}

printf '%s\n' 'export const used = 1, spare = 2;' > "$TMP/a.ts"
printf '%s\n' 'import { used } from "./barrel";' > "$TMP/main.ts"
printf '%s\n' 'export { used } from "./a";' > "$TMP/barrel.ts"
printf '%s\n' '{"files":[{"path":"a.ts","internal":true},{"path":"main.ts"},{"path":"barrel.ts"}]}' > "$project"
check 1 --unused-exports="$project"
test ! -e "$CACHE"
parity 1
reuse 1
printf '%s\n' '{"files":[{"path":"./barrel.ts","internal":false},{"path":"main.ts"},{"path":"a.ts","internal":true}]}' > "$project"
reuse 1

printf '%s\n' 'export { used, spare } from "./a";' > "$TMP/barrel.ts"
parity 0
reuse 0

# A missing listed source remains an input error even with a matching manifest.
mv "$TMP/barrel.ts" "$TMP/renamed.ts"
parity 2
printf '%s\n' 'export { used } from "./a";' > "$TMP/barrel.ts"
parity 1
rm "$TMP/barrel.ts"
printf '%s\n' '{"files":[{"path":"a.ts","internal":true},{"path":"main.ts"}]}' > "$project"
parity 0
reuse 0
# Files outside the manifest cannot satisfy a missing dependency.
printf '%s\n' 'export { used } from "./a";' > "$TMP/barrel.ts"
reuse 0
printf '%s\n' '{"files":[{"path":"a.ts","internal":true},{"path":"main.ts"},{"path":"barrel.ts"}]}' > "$project"
parity 1

printf '%s\n' 'import { used } from "./renamed";' > "$TMP/main.ts"
printf '%s\n' 'export { used } from "./a";' > "$TMP/renamed.ts"
printf '%s\n' '{"files":[{"path":"a.ts","internal":true},{"path":"main.ts"},{"path":"renamed.ts"}]}' > "$project"
parity 1
printf '%s\n' '{"files":[{"path":"a.ts"},{"path":"main.ts"},{"path":"renamed.ts"}]}' > "$project"
parity 0
printf '%s\n' '{"files":[{"path":"a.ts","internal":true},{"path":"main.ts"},{"path":"renamed.ts"}]}' > "$project"
parity 1

# Cyclic dependencies still use the same closed manifest snapshot.
printf '%s\n' 'export * from "./main";' >> "$TMP/renamed.ts"
parity 1
reuse 1

# A wrong format and a damaged payload with an otherwise matching key are misses.
printf '%s\n' 'invalid record' > "$CACHE"
parity 1
reuse 1
printf '%s\n' 'extra bytes' >> "$CACHE"
parity 1
reuse 1

check 2 "$CACHE_FLAG" --lint "$TMP/a.ts"
check 2 "$CACHE_FLAG" --unused-exports="$TMP/duplicate.json"
check 1 --unused-exports="$project" --unused-exports-cache="$TMP/nonexistent"
test ! -e "$TMP/nonexistent"

rm "$CACHE"
mkdir "$CACHE"
parity 1
test -d "$CACHE"
