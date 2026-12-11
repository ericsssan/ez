#!/usr/bin/env bash
# Run the four parser conformance runners and compare their summary lines with
# tests/conformance/expected-parser.txt. Any difference fails, including
# improvements: update the expected file in the same change that moves a number.
#
# Usage: scripts/check-parser-conformance.sh [corpus-dir] [bin-dir]
#   corpus-dir  directory holding the conformance submodules (default: tests/conformance)
#   bin-dir     directory holding the runners from `zig build conformance-runners`
#               (default: zig-out/bin)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
corpus="${1:-$root/tests/conformance}"
bin="${2:-$root/zig-out/bin}"
expected="$root/tests/conformance/expected-parser.txt"

actual="$(mktemp)"
trap 'rm -f "$actual"' EXIT

"$bin/parser_tests_runner" "$corpus/test262-parser-tests" --compact | tail -n 1 >>"$actual"
"$bin/test262_runner" "$corpus/test262/test/language" --compact | tail -n 1 >>"$actual"
"$bin/babel_runner" "$corpus/babel/packages/babel-parser/test/fixtures" --compact | tail -n 1 >>"$actual"
"$bin/typescript_runner" "$corpus/typescript/tests/cases/conformance" --compact | tail -n 1 >>"$actual"

cat "$actual"
if ! diff -u "$expected" "$actual"; then
  echo "Parser conformance differs from tests/conformance/expected-parser.txt." >&2
  exit 1
fi
