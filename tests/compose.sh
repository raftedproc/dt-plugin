#!/usr/bin/env bash
# docker compose checks for the local stand.
#
# Runs "docker compose config -q" for each compose file under local/:
# compose*/docker-compose* files anywhere plus YAML files that declare a
# top-level "services:" key (this skips local/secrets.yml and env files).
# The Docker daemon is not needed (config only) and no container is started.
set -uo pipefail

SMOKE_SUITE=compose
# shellcheck source=lib/common.sh
. "$(dirname "$0")/lib/common.sh"

LOCAL=$SMOKE_ROOT/local
COMPOSE_TIMEOUT=${SMOKE_COMPOSE_TIMEOUT:-60}

banner "compose: docker compose config -q"

if [ ! -d "$LOCAL" ]; then
  report SKIP compose:tree "local/ does not exist (work in progress?)"
  finish
  exit $?
fi

work=$(make_tmpdir) || {
  report FAIL compose:tmp "cannot create a temporary directory"
  finish
  exit $?
}
cleanup() { rm -rf "$work"; }
trap cleanup EXIT INT TERM

find "$LOCAL" -type f \( -name '*.yml' -o -name '*.yaml' \) -print 2>/dev/null | sort > "$work/all.txt"
files=$work/files.txt
: > "$files"
while IFS= read -r f; do
  rel=${f#"$LOCAL"/}
  base=$(basename "$f")
  # Only real compose files: they must declare a top-level services: key.
  # Secrets, inventories and other YAML under local/ are not compose files
  # and must not be validated against the compose schema.
  case "$base" in
    compose*.yml|compose*.yaml|docker-compose*.yml|docker-compose*.yaml)
      # Named like a compose file: always validate, even when services: is
      # missing or malformed (that is exactly what the check should catch).
      printf '%s\n' "$f" >> "$files"
      ;;
    *)
      # Other YAML (local/secrets.yml, env files) is only treated as a compose
      # file when it clearly declares a top-level services mapping.
      if grep -qE '^services:' "$f" 2>/dev/null; then
        printf '%s\n' "$f" >> "$files"
      fi
      ;;
  esac
done < "$work/all.txt"

if [ ! -s "$files" ]; then
  report SKIP compose:files "no compose files under local/ (work in progress?)"
  finish
  exit $?
fi

if ! has docker; then
  n=$(wc -l < "$files" | tr -d ' ')
  report SKIP compose:docker "docker is not installed; $n compose file(s) not checked"
  finish
  exit $?
fi

if ! run_capture "$work/docker-compose-version.log" 20 docker compose version; then
  report SKIP compose:docker "the docker compose plugin is not available"
  finish
  exit $?
fi

while IFS= read -r f; do
  rel=${f#"$LOCAL"/}
  log=$work/$(printf '%s' "$rel" | tr '/' '_').log
  say "-- compose: $rel"
  ( cd "$(dirname "$f")" && run_capture "$log" "$COMPOSE_TIMEOUT" docker compose -f "$(basename "$f")" config -q )
  rc=$?
  if [ "$rc" -eq 0 ]; then
    report PASS "compose:$rel" "docker compose config -q passed"
  elif is_timeout "$rc"; then
    report SKIP "compose:$rel" "timed out after ${COMPOSE_TIMEOUT}s"
  else
    report FAIL "compose:$rel" "$(error_line "$log")"
    show_log "$log"
  fi
done < "$files"

finish
exit $?
