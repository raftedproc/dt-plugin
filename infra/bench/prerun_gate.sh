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
  state=$(docker exec cdc-bench-replica mariadb -uroot -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_state'" 2>/dev/null | awk '{print $2}')
  backlog=$(docker exec cdc-bench-replica mariadb -uroot -N -e "SHOW GLOBAL STATUS LIKE 'Duckdb_cdc_backlog_records'" 2>/dev/null | awk '{print $2}')
  hold=$(docker exec cdc-bench-replica mariadb -uroot -N -e "SHOW GLOBAL VARIABLES LIKE 'duckdb_cdc_apply_hold'" 2>/dev/null | awk '{print $2}')
  if [ -z "$state" ] && [ -z "$backlog" ] && [ -z "$hold" ]; then
    note 'the replica answers nothing over its socket; the gate cannot check the stand here'
  else
  [ "${backlog:-x}" = 0 ] && ok "backlog is 0" || bad "backlog is ${backlog:-unknown}"
  [ "$hold" = OFF ] && ok "apply_hold is OFF" || bad "apply_hold is ${hold:-unknown}"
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
