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

# The search is the one of the native CLI, with and without --fix.
mkdir -p "$TMP/tree/node_modules/p" "$TMP/tree/.hidden" "$TMP/tree/locked"
for file in a.js z.d.ts .hidden/h.js node_modules/p/i.js; do printf 'debugger;\n' > "$TMP/tree/$file"; done
chmod 000 "$TMP/tree/locked"
trap 'chmod 755 "$TMP/tree/locked"; rm -rf "$TMP"' EXIT
# found <exit code> <files with a diagnostic> <arguments>
found() {
  local expected=$1 files=$2 actual=0
  shift 2
  "$NODE" "$ROOT/bin/ez.js" lint --json --config="$TMP/error.cjs" "$@" > "$TMP/out" 2> "$TMP/err" || actual=$?
  if [ "$actual" -ne "$expected" ] || [ "$("$NODE" -p 'JSON.parse(fs.readFileSync(process.argv[1])).map(r => path.relative(process.argv[2], r.file)).sort().join(" ")' "$TMP/out" "$TMP/tree")" != "$files" ]; then
    echo "Expected exit $expected and '$files', got $actual: $*"
    cat "$TMP/out" "$TMP/err"
    exit 1
  fi
}
for fix in '' --fix; do
  found 1 '.hidden/h.js a.js locked z.d.ts' $fix "$TMP/tree"
  grep -Fxq "ez: $TMP/tree/locked: could not read directory: AccessDenied" "$TMP/err"
  found 0 'node_modules/p/i.js' $fix "$TMP/tree/node_modules/p/i.js"
  check 2 $fix "$TMP/tree/node_modules"
  grep -Fq "all files in '$TMP/tree/node_modules' are ignored" "$TMP/out"
  check 0 $fix "$TMP/tree/none*"
  (cd "$TMP/tree" && check 1 --config="$TMP/error.cjs" $fix .hidden/ && grep -Fxq '.hidden/h.js' "$TMP/out")
done

# --fix writes to the files on the list only: not through a link, not to one that
# the config ignores.
mkdir -p "$TMP/fix/src" "$TMP/fix/.cache/release" "$TMP/fix/types" "$TMP/fix/.git" "$TMP/fix/node_modules/p" "$TMP/fix/secret"
for file in fix/src/a.js fix/src/keep.gen.js fix/.cache/release/y.cjs fix/types/t.d.ts fix/.git/h.js fix/node_modules/p/i.js outside.js; do
  printf 'if (1 === x) {}\n' > "$TMP/$file"
done
ln -s ../../outside.js "$TMP/fix/src/link.js"
chmod 000 "$TMP/fix/secret"
trap 'chmod 755 "$TMP/tree/locked" "$TMP/fix/secret"; rm -rf "$TMP"' EXIT
printf 'module.exports = [{ignores:[".cache/","**/*.d.ts","**/*.gen.js","!src/keep.gen.js","secret/"]},{rules:{yoda:"error"}}]' > "$TMP/fix/eslint.config.cjs"
(cd "$TMP/fix" && "$NODE" "$ROOT/bin/ez.js" lint --fix . .cache/release/y.cjs > "$TMP/out" 2>&1)
fixed=$(cd "$TMP" && grep -l 'x === 1' fix/src/*.js fix/.cache/release/y.cjs fix/types/t.d.ts fix/.git/h.js fix/node_modules/p/i.js outside.js | tr '\n' ' ')
[ "$fixed" = 'fix/src/a.js fix/src/keep.gen.js ' ] || { echo "Fixed: $fixed"; cat "$TMP/out"; exit 1; }
grep -Fq 'File ignored because of a matching ignore pattern.' "$TMP/out"

# A config exported as a promise, or another thenable, is awaited.
mkdir -p "$TMP/async/gen"
CONFIG='[{ignores:["gen/"]},{rules:{yoda:"error"}}]'
async_config() { # <exit code> <file name> <source>
  local actual=0
  for file in a.js gen/g.js; do printf 'var a = 1; if (1 === a) {}\n' > "$TMP/async/$file"; done
  rm -f "$TMP"/async/eslint.config.*
  printf '%s\n' "$3" > "$TMP/async/$2"
  (cd "$TMP/async" && "$NODE" "$ROOT/bin/ez.js" lint --fix . > "$TMP/out" 2>&1) || actual=$?
  fixed=$(cd "$TMP/async" && grep -l 'a === 1' a.js gen/g.js | tr '\n' ' ')
  [ "$actual" -eq "$1" ] || { echo "Expected exit $1, got $actual: $3"; cat "$TMP/out"; exit 1; }
}
for config in "eslint.config.mjs|export default Promise.resolve($CONFIG)" "eslint.config.cjs|module.exports = Promise.resolve($CONFIG)" \
  "eslint.config.mjs|export default { then(done) { done($CONFIG) } }"; do
  async_config 0 "${config%%|*}" "${config#*|}"
  [ "$fixed" = 'a.js ' ] || { echo "Fixed '$fixed' with $config"; exit 1; }
done
for config in 'eslint.config.mjs|export default Promise.reject(new Error("no plugin"))' 'eslint.config.cjs|module.exports = Promise.reject(new Error("no plugin"))'; do
  async_config 2 "${config%%|*}" "${config#*|}"
  [ -z "$fixed" ] || { echo "Fixed '$fixed' with $config"; exit 1; }
  grep -q 'Failed to load config file .*eslint.config.*: no plugin' "$TMP/out"
done
echo 'Node file search tests passed'
