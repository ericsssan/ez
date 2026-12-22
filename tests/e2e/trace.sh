# Keep progress visible even when a fixture captures stdout and stderr.
exec 3>&2

# A timeout must fail the suite even if the current assertion expects a
# nonzero status or runs the command in a pipeline or command substitution.
trap 'exit 124' USR1

run_e2e() {
  local status=0
  node "$SCRIPT_DIR/trace-child.cjs" "${0##*/}" "$@" || status=$?
  if [ "$status" -eq 124 ]; then
    kill -USR1 "$$"
  fi
  return "$status"
}
