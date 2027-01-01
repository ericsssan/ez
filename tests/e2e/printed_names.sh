#!/bin/bash
# A file name or a name in the source cannot break a line of the output, and an
# ordinary name is printed as it is. One check for each output format.
set -eu
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
BIN="${EZ_BIN:-$ROOT/zig-out/bin/ez}"
printf '[e2e %s] preparing fixtures\n' "${0##*/}" >&3
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cd "$TMP"

ODD=$'dir/x\ny\x1b.mjs'
PLAIN='dir/my file é.mjs'
mkdir dir
# The second export of one name is a parse error that repeats the name.
printf '%s\n' 'const a = 1; export { a as "p\nq" }; export { a as "p\nq" };' > "$ODD"
printf '%s\n' 'const a = 1; export { a as "né e" }; export { a as "né e" };' > "$PLAIN"

expect() {
    local name=$1 expected=$2 status=0
    shift 2
    run_e2e "$BIN" "$@" > output 2>&1 || status=$?
    if [ "$(cat output)" != "$expected" ]; then
        printf 'FAIL: %s (exit %s)\nexpected:\n%s\ngot:\n' "$name" "$status" "$expected"
        cat output
        exit 1
    fi
}

ODD_ERROR="dir/x\\ny\\u001b.mjs:2:1: error: Duplicate export 'p\\nq'"
PLAIN_ERROR="dir/my file é.mjs:2:1: error: Duplicate export 'né e'"
expect 'text, one file' "$ODD_ERROR" --lint --rule=no-debugger "$ODD"
expect 'text, one ordinary file' "$PLAIN_ERROR" --lint --rule=no-debugger "$PLAIN"
expect 'text, directory' "$PLAIN_ERROR

$ODD_ERROR

2 problems (2 errors, 0 warnings)" --lint --rule=no-debugger dir

json() { printf '{"file":"%s","line":2,"column":1,"severity":"error","rule":null,"message":"Duplicate export '"'%s'"'"}' "$1" "$2"; }
expect 'JSON, directory' "[
  $(json 'dir/my file é.mjs' 'né e'),
  $(json 'dir/x\ny\u001b.mjs' 'p\nq')
]" --lint --format=json --rule=no-debugger dir

printf '%s\n' '{"files":[{"path":"dir/x\ny\u001b.mjs","internal":true},{"path":"dir/my file é.mjs","internal":true}]}' > project.json
printf 'export const a\342\200\215b = 1;\n' > "$ODD"
printf 'export const né = 1;\n' > "$PLAIN"
expect 'unused exports' "dir/my file é.mjs:1:14: error(no-unused-exports): Export 'né' is unused.
dir/x\\ny\\u001b.mjs:1:14: error(no-unused-exports): Export 'a\\u200db' is unused." --unused-exports=project.json

printf '<a>\n</a>' > jsx.jsx
run_e2e "$BIN" --dump-tokens jsx.jsx > output
grep -Eq '^ +3 jsx_text +\\n$' output || { echo 'FAIL: tokens'; cat output; exit 1; }

expect 'message about a file' "ez: cannot access path 'no\\nfile.js': error.FileNotFound" --lint $'no\nfile.js'
echo 'Printed name checks passed'
