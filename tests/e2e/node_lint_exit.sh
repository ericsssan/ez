#!/bin/bash
set -eu
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NODE=${EZ_NODE:-node}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
printf 'debugger;\n' > "$TMP/a.js"
printf 'module.exports = [{rules:{"no-debugger":"warn"}}]' > "$TMP/warn.cjs"
printf 'module.exports = [{rules:{"no-debugger":"error"}}]' > "$TMP/error.cjs"
printf 'module.exports = [{rules:{"no-such-rule":"error"}}]' > "$TMP/unknown.cjs"
printf 'module.exports = [{rules:{"no-debugger":"bad"}}]' > "$TMP/severity.cjs"
printf 'not valid {' > "$TMP/bad.cjs"
check() {
  local expected=$1 actual=0
  shift
  "$NODE" "$ROOT/bin/ez.js" lint "$@" > "$TMP/out" 2>&1 || actual=$?
  if [ "$actual" -ne "$expected" ]; then head -c 2000 "$TMP/out"; exit 1; fi
  if [ "$expected" -eq 2 ]; then grep -q . "$TMP/out"; fi
}
check 2 "$TMP/missing/"
check 2 "$TMP/missing.js"
check 2 --config
check 2 --rule=no-such-rule "$TMP/a.js"
check 2 --config=
check 2 --config="$TMP/missing.cjs" "$TMP/a.js"
check 2 --config="$TMP/bad.cjs" "$TMP/a.js"
check 2 --config="$TMP/unknown.cjs" "$TMP/a.js"
check 2 --config="$TMP/severity.cjs" "$TMP/a.js"
printf 'module.exports = [{plugins:{custom:{rules:{ok:{create(){return {}}}}}},rules:{"custom/ok":"error"}}]' > "$TMP/plugin.cjs"
check 0 --config="$TMP/plugin.cjs" "$TMP/a.js"
check 0 --config="$TMP/warn.cjs" "$TMP/a.js"
grep -q no-debugger "$TMP/out"
check 1 --config="$TMP/error.cjs" "$TMP/a.js"
printf 'const x = 1; console.log(x);\n' > "$TMP/a.js"
check 0 --config="$TMP/error.cjs" "$TMP/a.js"
echo 'Node lint exit tests passed'
