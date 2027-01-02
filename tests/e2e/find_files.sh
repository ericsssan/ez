#!/bin/bash
# Which files `ez --lint` finds, and what it reports when it cannot read one.
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
TMP=$(mktemp -d)
trap 'chmod -R u+rwx "$TMP"; rm -rf "$TMP"' EXIT

add() {
  local file
  for file in "$@"; do
    mkdir -p "$(dirname "$file")"
    printf 'debugger;\n' > "$file"
  done
}
fail() {
  echo "$1"
  cat "$TMP/out" "$TMP/err"
  exit 1
}
# check <exit code> <files with a diagnostic> <arguments>, in text and JSON.
check() {
  local expected=$1 files=$2 format status actual
  shift 2
  for format in '' --format=json; do
    status=0
    run_e2e "$BIN" --lint --rule=no-debugger $format "$@" > "$TMP/out" 2> "$TMP/err" || status=$?
    [ "$status" -eq "$expected" ] || fail "Expected exit $expected, got $status: $format $*"
    [ "$expected" -ne 2 ] || continue
    actual=$(node -e '
      const text = require("fs").readFileSync(process.argv[1], "utf8");
      const files = process.argv[2] ? JSON.parse(text).map(d => d.file)
        : text.split("\n").filter(l => / (warning|error): /.test(l)).map(l => l.split(":")[0]);
      console.log(files.join(" "));' "$TMP/out" "$format")
    [ "$actual" = "$files" ] || fail "Expected '$files', got '$actual': $format $*"
  done
}

mkdir "$TMP/project"
cd "$TMP/project"
add .git/hook.js .hidden/a.js .dot.js node_modules/p/i.js src/a.js src/node_modules/q/i.js x.js/in.js
printf 'src/\n*.js\n' > .gitignore
all='.dot.js .hidden/a.js src/a.js x.js/in.js'
check 0 "$all" .
check 0 'src/a.js src/a.js' src src/a.js
check 0 'x.js/in.js' x.js

# A named file that is ignored gives a warning, a named directory is an error.
check 0 'node_modules/p/i.js' node_modules/p/i.js
grep -q '"severity":"warning","rule":null,"message":"File ignored by default because it is located under the node_modules directory."' "$TMP/out" || fail 'No reason'
check 0 '.git/hook.js src/a.js' .git/hook.js src/a.js
check 0 'src/../node_modules/p/i.js' src/../node_modules/p/i.js
for target in node_modules node_modules/p .git; do
  check 2 '' src "$target"
  grep -Fq "all files in '$target' are ignored" "$TMP/err" || fail 'No reason'
done
# Only the part of the path below the working directory counts.
(cd node_modules/p && check 0 'i.js' .)
check 0 'src/a.js' src/
check 0 'src/a.js' src//
check 0 './src/a.js' ./src

# With a config, the part below the directory of the nearest one counts, with
# and without patterns in it.
mkdir "$TMP/other"
for patterns in '' '"exclude":["none/**"],'; do
  config="{$patterns\"rules\":{\"no-debugger\":\"warn\"}}"
  echo "$config" > node_modules/p/ez.config.json
  lists() {
    local files=$1
    shift
    run_e2e "$BIN" --lint --format=json "$@" > "$TMP/out" 2> "$TMP/err"
    [ "$(node -p 'JSON.parse(require("fs").readFileSync(process.argv[1])).map(d => d.rule || "ignored").join(" ")' "$TMP/out")" = "$files" ] || fail "Expected '$files': $*"
  }
  lists no-debugger node_modules/p/i.js
  (cd "$TMP/other" && lists no-debugger ../project/node_modules/p/i.js)
  (cd node_modules/p && lists no-debugger .)
  rm node_modules/p/ez.config.json
  echo "$config" > ez.config.json
  lists ignored node_modules/p/i.js
  (cd "$TMP/other" && lists ignored ../project/node_modules/p/i.js)
  (cd node_modules/p && lists ignored i.js)
  rm ez.config.json
done

# Links are not followed, so a loop ends. A named link is.
ln -s .. src/up
ln -s ../x.js src/linked
add "$TMP/other/o.js"
ln -s ../../other/o.js src/link.js
check 0 "$all" .
check 0 'src/linked/in.js' src/linked

# What cannot be read is named with the reason, and the search goes on.
mkdir "$TMP/locked"
cd "$TMP/locked"
add a/a.js b/b.js c/c.js d.js e.js ok.js
chmod 000 b d.js
for strategy in '' pool pool2; do
  export EZ_STRATEGY="$strategy"
  check 1 'a/a.js b c/c.js d.js e.js ok.js' .
  grep -Fxq "Error reading directory 'b': error.AccessDenied" "$TMP/err" || fail 'No reason'
  grep -Fxq "Error reading file 'd.js': error.AccessDenied" "$TMP/err" || fail 'No reason'
done
check 1 'b' b
check 1 'b ok.js' b ok.js
check 1 'd.js ok.js' d.js ok.js
# The config can leave it out, but only with everything in it.
lint_config() {
  local expected=$1 status=0
  printf '{"exclude":["%s","d.js"],"rules":{"no-debugger":"warn"}}' "$2" > ez.config.json
  run_e2e "$BIN" --lint . > "$TMP/out" 2> "$TMP/err" || status=$?
  [ "$status" -eq "$expected" ] || fail "Expected exit $expected, got $status: exclude $2"
}
lint_config 0 'b/**'
lint_config 0 'b/**/*'
lint_config 0 '**/b/**'
for part in 'b/*' 'b/**/*.ts' 'b/*/*' 'b/*/**' '*/*/*' '*/*/**' 'b/?/**'; do
  lint_config 1 "$part"
  grep -Fxq "Error reading directory 'b': error.AccessDenied" "$TMP/err" || fail "Not named: exclude $part"
done
echo 'File search tests passed'
