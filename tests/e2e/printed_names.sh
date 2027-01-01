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

mkdir unreadable
printf ';' > $'unreadable/x\ny.js'
chmod 000 $'unreadable/x\ny.js'
expect 'unreadable file, text' 'Error reading file '\''unreadable/x\ny.js'\'': error.AccessDenied
unreadable/x\ny.js: error: could not read file

1 problem (1 error, 0 warnings)' --lint --no-config unreadable
expect 'unreadable file, JSON' 'Error reading file '\''unreadable/x\ny.js'\'': error.AccessDenied
[
  {"file":"unreadable/x\ny.js","line":null,"column":null,"severity":"error","rule":null,"message":"could not read file"}
]' --lint --format=json --no-config unreadable

# has_line <line> <command...>: the output has exactly this line.
has_line() {
    local line=$1
    shift
    run_e2e "$@" > output 2>&1 || true
    grep -Fxq -- "$line" output || { printf 'FAIL: expected the line:\n%s\ngot:\n' "$line"; cat output; exit 1; }
}

printf 'text' > $'x\ny.txt'
mkdir $'no\nlist'
chmod 111 $'no\nlist'
printf '{"files":[{"path":"no\\nfile.js"}]}' > missing.json
printf '{"rules":{"promise/avoid-new":"error"}}' > $'warn\n\xe2\x80\xae.json'
printf '{' > $'bad\n\xe2\x80\xae.json'
has_line "ez: cannot access path 'no\\nfile.js': error.FileNotFound" "$BIN" --lint $'no\nfile.js'
has_line "Error reading file 'unreadable/x\\ny.js': error.AccessDenied" "$BIN" --lint --no-config $'unreadable/x\ny.js'
has_line "Error reading file 'no\\nfile.js': error.FileNotFound" "$BIN" $'no\nfile.js'
has_line "ez: skipping 'x\\ny.txt' (not a recognized source file or directory)" "$BIN" --lint --no-config $'x\ny.txt'
has_line "Error reading directory 'no\\nlist': error.AccessDenied" "$BIN" --lint --no-config $'no\nlist'
has_line "ez: unknown rule 'a\\nb'" "$BIN" --lint $'--rule=a\nb' jsx.jsx
has_line 'Unknown option: --a\nb' "$BIN" $'--a\nb'
has_line "ez: cannot read project source './no\\nfile.js': error.FileNotFound" "$BIN" --unused-exports=missing.json
has_line "ez: unused-export check failed for 'no\\nfile.json': error.FileNotFound" "$BIN" $'--unused-exports=no\nfile.json'
has_line "ez: cannot load config 'bad\\n\\u202e.json': invalid JSON at line 1, column 2 (UnexpectedEndOfInput)" "$BIN" --lint $'--config=bad\n\xe2\x80\xae.json' jsx.jsx
has_line "ez: warning: warn\\n\\u202e.json: the setting for 'promise/avoid-new' is not applied; ez calls this rule 'avoid-new'" "$BIN" --lint $'--config=warn\n\xe2\x80\xae.json' jsx.jsx

printf '%s\n' 'module.exports = [{ languageOptions: { parser: { meta: { name: "a\nb" }, parse() {} } } }];' > parser.cjs
has_line 'Unknown command: a\nb' node "$ROOT/bin/ez.js" $'a\nb'
has_line 'Unknown option: --a\nb' node "$ROOT/bin/ez.js" lint $'--a\nb'
has_line "ez: custom parsers are not supported (languageOptions.parser: a\\nb); files configured with one are parsed by ez, its parse errors are not reported, and files it can't parse are not fixed." \
    node "$ROOT/bin/ez.js" lint --config parser.cjs jsx.jsx
echo 'Printed name checks passed'
