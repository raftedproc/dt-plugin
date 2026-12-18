#!/usr/bin/env bash
# Shared helpers for tests/*.sh. Sourced by every check script.
#
# Reporting contract:
#   * standalone run: report() prints aligned "STATUS check detail" rows;
#   * under tests/smoke.sh (SMOKE_RESULTS set): report() appends TSV rows and
#     smoke.sh prints the combined table.
#
# Every check script ends with finish(), which exits with:
#   0  no FAIL rows
#   1  at least one FAIL row
#  77  nothing was checked (all SKIP or a missing prerequisite)

_lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SMOKE_TESTS_DIR=$(cd "$_lib_dir/.." && pwd)
SMOKE_ROOT=${SMOKE_ROOT:-$(cd "$SMOKE_TESTS_DIR/.." && pwd)}

SMOKE_SUITE=${SMOKE_SUITE:-$(basename "$0" .sh)}
SMOKE_RESULTS=${SMOKE_RESULTS:-}
SMOKE_VERBOSE=${SMOKE_VERBOSE:-0}

_pass=0
_fail=0
_skip=0

# Progress goes to stderr so stdout stays a clean table.
say() {
  printf '%s\n' "$*" >&2
}

# Standalone: print the banner on stdout. Under smoke.sh: prefix it with --.
banner() {
  if [ -z "$SMOKE_RESULTS" ]; then
    printf '%s\n' "$*"
  else
    say "-- $*"
  fi
}

# One line, no tabs, at most 160 characters.
sanitize() {
  local s
  s=$(printf '%s' "${1:-}" | tr '\n\r\t' '   ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//')
  printf '%s' "${s:0:160}"
}

# report PASS|FAIL|SKIP <check-id> [detail]
report() {
  local status=$1 check=$2 detail
  detail=$(sanitize "${3:-}")
  case "$status" in
    PASS) _pass=$((_pass + 1)) ;;
    FAIL) _fail=$((_fail + 1)) ;;
    SKIP) _skip=$((_skip + 1)) ;;
    *) say "tests: unknown status '$status'"; return 1 ;;
  esac
  if [ -n "$SMOKE_RESULTS" ]; then
    printf '%s\t%s\t%s\t%s\n' "$status" "$SMOKE_SUITE" "$check" "$detail" >>"$SMOKE_RESULTS"
    if [ "$status" = FAIL ]; then
      printf 'FAIL  %s  %s\n' "$check" "$detail" >&2
    fi
  else
    printf '%-5s %-44s %s\n' "$status" "$check" "$detail"
  fi
}

# Print captured command output when SMOKE_VERBOSE=1.
show_log() {
  local file=$1
  [ "$SMOKE_VERBOSE" = 1 ] || return 0
  [ -f "$file" ] || return 0
  say "----- $(basename "$file"): last 25 lines -----"
  tail -25 "$file" >&2
}

finish() {
  local total=$((_pass + _fail + _skip))
  if [ -z "$SMOKE_RESULTS" ]; then
    printf '\n%s: %d checks, %d passed, %d failed, %d skipped\n' \
      "$SMOKE_SUITE" "$total" "$_pass" "$_fail" "$_skip"
  fi
  if [ "$_fail" -gt 0 ]; then
    return 1
  fi
  if [ "$total" -eq 0 ] || [ "$_pass" -eq 0 ]; then
    return 77
  fi
  return 0
}

has() {
  command -v "$1" >/dev/null 2>&1
}

make_tmpdir() {
  mktemp -d "${TMPDIR:-/tmp}/cdc-smoke.XXXXXX"
}

# Run a command with a wall-clock limit when a timeout tool is available.
run_limited() {
  local secs=$1
  shift
  if [ "$secs" -le 0 ]; then
    "$@"
    return $?
  fi
  if has timeout; then
    timeout "$secs" "$@"
    return $?
  fi
  if has gtimeout; then
    gtimeout "$secs" "$@"
    return $?
  fi
  if has perl; then
    perl -e 'alarm shift; exec @ARGV' "$secs" "$@"
    return $?
  fi
  "$@"
}

# run_capture <log-file> <timeout-seconds> <command...>
run_capture() {
  local out=$1 secs=$2
  shift 2
  if [ "$secs" -le 0 ]; then
    "$@" >"$out" 2>&1
    return $?
  fi
  run_limited "$secs" "$@" >"$out" 2>&1
}

# Exit codes of timeout(1), gtimeout(1) and the perl fallback.
is_timeout() {
  case "$1" in
    124|137|142) return 0 ;;
    *) return 1 ;;
  esac
}

# First line that looks like an error, else the last non-empty line.
error_line() {
  local line
  line=$(grep -m1 -E '^(Error|ERROR|error:|fatal:|\[ERROR\])' "$1" 2>/dev/null | head -1)
  if [ -z "$line" ]; then
    line=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -1)
  fi
  printf '%s' "$line"
}

# "path (branch@sha +dirty)" for the smoke.sh header.
repo_info() {
  local branch head dirty=""
  if has git && git -C "$SMOKE_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    branch=$(git -C "$SMOKE_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null)
    head=$(git -C "$SMOKE_ROOT" rev-parse --short HEAD 2>/dev/null)
    if [ -n "$(git -C "$SMOKE_ROOT" status --porcelain 2>/dev/null | head -1)" ]; then
      dirty=" +dirty"
    fi
    printf '%s (%s@%s%s)' "$SMOKE_ROOT" "$branch" "$head" "$dirty"
  else
    printf '%s (not a git repository)' "$SMOKE_ROOT"
  fi
}

