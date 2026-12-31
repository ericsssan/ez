#!/bin/bash
# The binary runs no-unused-vars itself, with the severity and options of the
# config, and names an option it cannot use.
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
printf '[e2e %s] preparing fixtures\n' "${0##*/}" >&3
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir "$TMP/src"

cat > "$TMP/src/a.js" <<'JS'
/* exported kept */
var kept, dropped, _ignored;
function f(first, used, last) { return used; }
// eslint-disable-next-line no-unused-vars
var disabled;
let written = 0; written = f();
JS

# check <exit code> <setting> <expected severity and positions>
check() {
    printf '{"languageOptions":{"sourceType":"script"},"categories":%s,"rules":{"no-unused-vars":%s}}' \
        '{"correctness":"off","suspicious":"off","style":"off","performance":"off"}' "$2" > "$TMP/ez.config.json"
    # One file, a directory and each strategy take different paths through the CLI.
    for strategy in '' pool pool2; do
        for target in "$TMP/src/a.js" "$TMP/src"; do
            code=0
            EZ_STRATEGY="$strategy" run_e2e "$BIN" --lint --config="$TMP/ez.config.json" "$target" > "$TMP/output" 2>&1 || code=$?
            actual=$(sed -n 's/^.*a\.js:\([0-9:]*\): \([a-z]*\)(no-unused-vars)$/\2 \1/p' "$TMP/output" | tr '\n' ' ')
            if [ "$code" != "$1" ] || [ "$actual" != "$3" ]; then
                cat "$TMP/output"
                echo "$2 on $target: expected exit $1 and '$3', got exit $code and '$actual'" >&2
                exit 1
            fi
        done
    done
}
# reject <setting> <expected message>
reject() {
    printf '{"rules":{"no-unused-vars":%s}}' "$1" > "$TMP/ez.config.json"
    code=0
    run_e2e "$BIN" --lint --config="$TMP/ez.config.json" "$TMP/src/a.js" > "$TMP/output" 2>&1 || code=$?
    if [ "$code" != 2 ] || ! grep -qF -- "$2" "$TMP/output"; then
        cat "$TMP/output"
        echo "$1: expected exit 2 and '$2', got exit $code" >&2
        exit 1
    fi
}

# The expected line:column pairs are ESLint's.
check 1 '"error"' 'error 2:11 error 2:20 error 3:25 error 6:18 '
check 0 '"warn"' 'warning 2:11 warning 2:20 warning 3:25 warning 6:18 '
check 0 '"off"' ''
check 1 '["error",{"args":"all","varsIgnorePattern":"^_"}]' 'error 2:11 error 3:12 error 3:25 error 6:18 '
check 1 '["error","local"]' 'error 3:25 '
printf '  ok: no-unused-vars follows the severity and options of the config\n'

# The output that the changelog describes: no message.
"$BIN" --lint --config="$TMP/ez.config.json" --format=json "$TMP/src/a.js" > "$TMP/output" || true
if ! grep -q '"no-unused-vars"' "$TMP/output" || ! grep -Eq '"message": ?null' "$TMP/output"; then
    cat "$TMP/output"
    exit 1
fi

reject '["error",{"arg":"all"}]' "option 'arg' of rule 'no-unused-vars' is not an option of this rule"
reject '["error",{"varsIgnorePattern":"^\\p{Lu}"}]' \
    "option 'varsIgnorePattern' of rule 'no-unused-vars' uses a Unicode property escape, which ez does not support"
for pattern in 'a*{2}' 'x{2,1}' '[z-a]' ']' '\\-'; do
    reject '["error",{"varsIgnorePattern":"'"$pattern"'"}]' \
        "option 'varsIgnorePattern' of rule 'no-unused-vars' is not a valid regular expression"
done
printf '  ok: options of no-unused-vars that ez cannot use end the run\n'
