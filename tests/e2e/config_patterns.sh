#!/bin/bash
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
TMP=$(cd "$TMP" && pwd -P)

mkdir -p "$TMP/project/src/generated" "$TMP/outside"
for file in src/keep.js src/generated/skip.js other.js; do
  printf 'debugger;\n' > "$TMP/project/$file"
done
printf '%s\n' '{"include":["src/**"],"exclude":["src/generated/**"],"rules":{"no-debugger":"error"}}' \
  > "$TMP/project/ez.config.json"

check() {
  local cwd=$1 expected=$2 status=0
  shift 2
  (cd "$cwd" && run_e2e "$BIN" --lint --format=json "$@") > "$TMP/output" 2>&1 || status=$?
  if [ "$expected" -eq 1 ] && [ "$status" -eq 1 ] &&
    grep -q 'keep\.js".*"severity":"error","rule":"no-debugger"' "$TMP/output" &&
    ! grep -Eq '(skip|other)\.js"' "$TMP/output"; then
    return
  fi
  if [ "$expected" -eq 0 ] && [ "$status" -eq 0 ] && [ "$(cat "$TMP/output")" = '[]' ]; then
    return
  fi
  cat "$TMP/output"
  echo "Expected exit $expected with matching diagnostics, got $status in $cwd: $*"
  exit 1
}

check "$TMP/project" 1 .
for target in project/ ./project/ project//src/../ "$TMP/project/"; do
  check "$TMP" 1 "$target"
done
check "$TMP/project" 1 ./src/
check "$TMP/outside" 1 ../project/

# A named file that the patterns leave out gives a warning, alone or in a list.
ignored() {
  grep -Fq "\"file\":\"$1\",\"line\":null,\"column\":null,\"severity\":\"warning\",\"rule\":null,\"message\":\"$2\"" "$TMP/output" && return
  cat "$TMP/output"
  echo "Expected '$2' for $1"
  exit 1
}
by_pattern='File ignored because of a matching ignore pattern.'
by_include='File ignored because no matching configuration was supplied.'
status=0
(cd "$TMP" && run_e2e "$BIN" --lint --format=json project/src/keep.js project/src/generated/skip.js project/other.js) > "$TMP/output" || status=$?
[ "$status" -eq 1 ]
grep -q 'keep\.js".*"rule":"no-debugger"' "$TMP/output"
[ "$(grep -c '"rule":"no-debugger"' "$TMP/output")" -eq 1 ]
ignored project/src/generated/skip.js "$by_pattern"
ignored project/other.js "$by_include"
(cd "$TMP/project" && run_e2e "$BIN" --lint --format=json src/generated/skip.js) > "$TMP/output"
ignored src/generated/skip.js "$by_pattern"
(cd "$TMP/project" && run_e2e "$BIN" --lint --format=json other.js) > "$TMP/output"
ignored other.js "$by_include"

# The same file passed explicitly uses patterns relative to the working directory.
check "$TMP/project" 1 --config=ez.config.json .
check "$TMP" 0 --config=project/ez.config.json project/
printf '%s\n' '{"include":["project/src/**"],"exclude":["project/src/generated/**"],"rules":{"no-debugger":"error"}}' \
  > "$TMP/project/explicit.json"
check "$TMP" 1 --config=project/explicit.json project/
check "$TMP" 1 --config="$TMP/project/explicit.json" "$TMP/project/"

# A leading ./ works on both include and exclude patterns.
printf '%s\n' '{"include":["./src/**"],"exclude":["./src/generated/**"],"rules":{"no-debugger":"error"}}' \
  > "$TMP/project/ez.config.json"
check "$TMP/project" 1 ./src/
check "$TMP" 1 project/
check "$TMP/project" 1 --config=ez.config.json ./src/
check "$TMP" 0 --config=project/ez.config.json project/
printf '%s\n' '{"include":["./project/src/**"],"exclude":["./project/src/generated/**"],"rules":{"no-debugger":"error"}}' \
  > "$TMP/project/explicit.json"
check "$TMP" 1 --config=project/explicit.json ./project/
echo 'Native config pattern tests passed'
