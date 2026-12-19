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
printf 'debugger;\n' > "$TMP/a.js"
printf 'module.exports = [{rules:{"no-debugger":"off","no-console":"off"}}]' > "$TMP/off.cjs"
check 0 --config="$TMP/off.cjs" "$TMP/a.js"
cp "$TMP/a.js" "$TMP/before"
check 0 --fix --config="$TMP/off.cjs" "$TMP/a.js"
cmp "$TMP/before" "$TMP/a.js"
printf 'module.exports = [{rules:{"no-debugger":"off","no-console":"error"}}]' > "$TMP/mixed.cjs"
check 0 --config="$TMP/mixed.cjs" "$TMP/a.js"
printf 'module.exports = [{plugins:{custom:{rules:{disabled:{create(){throw Error("disabled ran")}},report:{create(context){return {Program(node){context.report({node,message:"reported"})}}}}}}},rules:{"custom/disabled":"off","custom/report":"error"}}]' > "$TMP/report.cjs"
check 1 --config="$TMP/report.cjs" "$TMP/a.js"
grep -q custom/report "$TMP/out"
printf 'module.exports = [{plugins:{custom:{rules:{disabled:{create(){throw Error("disabled ran")}}}}},rules:{"custom/disabled":"off"}}]' > "$TMP/disabled.cjs"
check 0 --config="$TMP/disabled.cjs" "$TMP/a.js"
check 0 --fix --config="$TMP/disabled.cjs" "$TMP/a.js"
cmp "$TMP/before" "$TMP/a.js"
printf 'module.exports = null' > "$TMP/null.cjs"
check 2 --config="$TMP/null.cjs" "$TMP/a.js"
printf 'export default null' > "$TMP/null.mjs"
check 2 --config="$TMP/null.mjs" "$TMP/a.js"
printf 'module.exports = [{rules:false}]' > "$TMP/falsy.cjs"
check 2 --config="$TMP/falsy.cjs" "$TMP/a.js"
echo 'Node disabled-rule regressions passed'
printf 'module.exports = [{rules:null}]' > "$TMP/falsy.cjs"
check 2 --config="$TMP/falsy.cjs" "$TMP/a.js"
printf 'module.exports = [{rules:0}]' > "$TMP/falsy.cjs"
check 2 --config="$TMP/falsy.cjs" "$TMP/a.js"
printf 'module.exports = [{rules:""}]' > "$TMP/falsy.cjs"
check 2 --config="$TMP/falsy.cjs" "$TMP/a.js"
check 0 --fix --config="$TMP/mixed.cjs" "$TMP/a.js"
cmp "$TMP/before" "$TMP/a.js"
# A short core rule name must not enable a namespaced plugin rule.
cat > "$TMP/collision.cjs" <<'CONFIG'
const plugin = {rules:{"no-debugger":{meta:{fixable:"code"},create(context){return {
  DebuggerStatement(node){context.report({node,message:"custom autofix",fix(fixer){return fixer.remove(node)}})}
}}}}};
module.exports = [{plugins:{custom:plugin},rules:{"no-debugger":"off","no-console":"error"}}];
CONFIG
printf 'debugger;\n' > "$TMP/a.js"
cp "$TMP/a.js" "$TMP/before"
check 0 --config="$TMP/collision.cjs" "$TMP/a.js"
if grep -q no-debugger "$TMP/out"; then echo "Unexpected disabled rule diagnostic"; exit 1; fi
check 0 --fix --config="$TMP/collision.cjs" "$TMP/a.js"
if grep -q no-debugger "$TMP/out"; then echo "Unexpected disabled rule diagnostic"; exit 1; fi
cmp "$TMP/before" "$TMP/a.js"
# Explicitly enabling the full ID must execute the same real autofix.
cat >> "$TMP/collision.cjs" <<'CONFIG'
module.exports[0].rules["custom/no-debugger"] = "error";
CONFIG
check 1 --config="$TMP/collision.cjs" "$TMP/a.js"
grep -q custom/no-debugger "$TMP/out"
check 0 --fix --config="$TMP/collision.cjs" "$TMP/a.js"
printf '\n' > "$TMP/expected"
if ! cmp -s "$TMP/expected" "$TMP/a.js"; then echo "Autofix bytes differ from expected"; exit 1; fi
check 0 --config="$TMP/error.cjs" "$TMP/unmatched-*.js"
echo 'Exact rule ID and glob regressions passed'
printf 'module.exports = [{rules:{}}]' > "$TMP/empty.cjs"
printf 'debugger;\n' > "$TMP/a.js"
check 0 --config="$TMP/empty.cjs" "$TMP/a.js"
if grep -q no-debugger "$TMP/out"; then echo "Unexpected disabled rule diagnostic"; exit 1; fi

printf 'module.exports = [{}]' > "$TMP/default.cjs"
check 0 --config="$TMP/default.cjs" "$TMP/a.js"
grep -q no-debugger "$TMP/out"
