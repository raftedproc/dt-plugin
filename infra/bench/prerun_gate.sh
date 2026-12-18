#!/bin/bash
# Pre-run gate: what must be green before a measurement campaign starts.
#
# Running a series is the most expensive thing this repository does: it needs a
# quiet window and hours of machine time. A defect found after the fact costs the
# whole series, so every campaign goes through this gate first.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

fail=0
ok()   { printf 'PASS  %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*"; fail=$((fail + 1)); }
note() { printf '      %s\n' "$*"; }

field() {
  awk -F '\t' -v n="$2" 'tolower($1) == tolower(n) && !found { print $2; found = 1 }' <<<"$1"
}

stand_gate() {
  local state backlog buffered hold pace
  state=$(field "$1" Duckdb_cdc_state)
  backlog=$(field "$1" Duckdb_cdc_backlog_records)
  if [ -z "$backlog" ]; then backlog=$(field "$1" Duckdb_cdc_pending_records); fi
  buffered=$(field "$1" Duckdb_cdc_buffered_records)
  hold=$(field "$2" duckdb_cdc_apply_hold)
  pace=$(field "$2" duckdb_cdc_reader_max_tps)
  if [ "$state" = RUNNING ]; then ok 'CDC state is RUNNING'; else bad "CDC state is ${state:-unknown}$([ "$state" = ERROR ] && printf ': %s' "$(field "$1" Duckdb_cdc_error)")"; fi
  if [ "$backlog" = 0 ]; then ok 'backlog is 0'; else bad "backlog is ${backlog:-unknown}"; fi
  if [ "$buffered" = 0 ]; then ok 'reader buffer is 0'; else bad "reader buffer is ${buffered:-unknown} records"; fi
  if [ "$hold" = OFF ]; then ok 'apply_hold is OFF'; else bad "apply_hold is ${hold:-unknown}"; fi
  if [ "$pace" = 0 ]; then ok 'reader_max_tps is 0 (no throttle)'; else bad "reader_max_tps is ${pace:-unknown}"; fi
}

if [ "${PRERUN_GATE_LIB:-0}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

echo '== static checks'
if bash bench/tests/smoke.sh >/tmp/prerun-smoke.log 2>&1; then ok 'bench smoke'; else bad 'bench smoke (see /tmp/prerun-smoke.log)'; fi
if bash scripts/check-secrets.sh --quiet >/tmp/prerun-secrets.log 2>&1; then ok 'no leaked secrets'; else bad 'secret scan (see /tmp/prerun-secrets.log)'; fi
if git diff --quiet && git diff --cached --quiet; then ok 'working tree clean (the run is reproducible from HEAD)'; else bad 'working tree has uncommitted changes'; fi

echo '== review gate'
if ls docs/reviews/*review*.md >/dev/null 2>&1; then
  ok 'review reports exist'
  note "newest: $(ls -t docs/reviews/*review*.md | head -1)"
  note 'the report must cover the harness AND the methodology of this campaign'
else
  bad 'no review report in docs/reviews/'
fi

echo '== stand'
running=$(docker inspect -f '{{.State.Running}}' cdc-bench-replica 2>/dev/null || true)
if [ "$running" = true ]; then
  stand_status=$(docker exec cdc-bench-replica mariadb -uroot -N -B -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc%'" 2>/dev/null || true)
  stand_settings=$(docker exec cdc-bench-replica mariadb -uroot -N -B -e "SHOW GLOBAL VARIABLES LIKE 'duckdb_cdc%'" 2>/dev/null || true)
  if [ -z "$stand_status" ] && [ -z "$stand_settings" ]; then
    note 'the replica answers nothing over its socket; the gate cannot check the stand here'
  else
    stand_gate "$stand_status" "$stand_settings"
  fi
else
  note 'the stand replica is not running on this host; run the gate on the stand host'
fi

echo '== checklist (fill in by hand)'
cat <<'EOF'
  [ ] the methodology of this campaign was reviewed by someone else
  [ ] the harness code that will run was reviewed in the same pass
  [ ] blockers from that review are fixed
  [ ] A/A calibration was run in the same window, at least 5 runs
  [ ] the primary metric is chosen (stage CPU time for toggles, TPS for end-to-end)
  [ ] the fixture size matches --table-size
  [ ] nothing else runs on the host during the window
  [ ] the window length is written down before the start
EOF

if [ "$fail" -gt 0 ]; then
  printf "\n== %d gate(s) failed: do not start the measurements\n" "$fail"
  exit 1
fi
printf "\n== gates passed; the manual checklist above still applies\n"
