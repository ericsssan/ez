#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/trace.sh"
BIN="$SCRIPT_DIR/../../zig-out/bin/ez"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

printf '%s\n' 'type Direct = async;' 'type Nested = Box<async<string>>;' > "$TMP/async.ts"
run_e2e "$BIN" --dump-ast "$TMP/async.ts" > "$TMP/actual"

printf '%s\n' 'root
  ts_type_alias_decl
    ts_type_reference
      identifier "async"
    identifier "Direct"
  ts_type_alias_decl
    ts_type_reference
      identifier "Box"
      ts_type_reference
        identifier "async"
        ts_type_reference
          identifier "string"
    identifier "Nested"' > "$TMP/expected"
diff -u "$TMP/expected" "$TMP/actual"
printf '  ok: TypeScript async type references carry their names and nested type arguments\n'
