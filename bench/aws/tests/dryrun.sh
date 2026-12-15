#!/usr/bin/env bash
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
CAMP=$ROOT/bench/aws/campaign.sh
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
expect() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got $2, want $3)"; fi; }

export CAMPAIGN_NO_AWS=1
WS=orch
CDIR=$ROOT/local/artifacts/aws/$WS/campaign

if ! docker ps --format '{{.Names}}' | grep -q '^orch-source$'; then
  echo "SKIP  the docker stand 'orch' is not running; see bench/aws/README.md, section dry run"
  exit 0
fi

rm -rf "$CDIR" "$ROOT/local/artifacts/aws/$WS/bench"
for ph in preflight up provision metrics; do "$CAMP" local "$ph" > /dev/null 2>&1 || fail "phase $ph"; done
pass "preflight, up, provision and metrics phases"

CAMPAIGN_FAIL_AT=live-600-a "$CAMP" local run > "$CDIR/run1.log" 2>&1
expect "forced failure stops the run phase with rc 40" "$?" 40
st=$(awk -F'\t' '$1=="step:live-600-a"{print $2}' "$CDIR/state.tsv")
expect "failed step is recorded" "$st" "failed"
st=$(awk -F'\t' '$1=="step:live-300-a"{print $2}' "$CDIR/state.tsv")
expect "the step before it stays done" "$st" "done"

CAMPAIGN_FORCE_INVALID=live-600-a "$CAMP" local run > "$CDIR/run2.log" 2>&1
expect "resume finishes the remaining steps" "$?" 0
grep -q 'step live-300-a already done' "$CDIR/run2.log" && pass "resume skips the step that is done" || fail "resume did not skip live-300-a"
att=$(awk -F'\t' '$1=="step:live-600-a"{print $6}' "$CDIR/state.tsv")
[ "${att:-0}" -ge 3 ] && pass "an invalid attempt is retried with a new label (attempts=$att)" || fail "no retry after an invalid attempt (attempts=$att)"
for id in live-300-a live-600-a drain-a placement-client; do
  st=$(awk -F'\t' -v k="step:$id" '$1==k{print $2}' "$CDIR/state.tsv")
  expect "step $id is done" "$st" "done"
done
statout=$("$CAMP" local status 2>&1)
printf '%s\n' "$statout" | grep -q '^steps=4/4' && pass "status reports 4/4 steps" || fail "status steps"
"$CAMP" local doctor > "$CDIR/doctor.txt" 2>&1
expect "doctor finds no failing check on a healthy stand" "$?" 0

"$CAMP" local down > /dev/null 2>&1
expect "down phase" "$?" 0
ls "$CDIR"/state.tsv.destroyed.* > /dev/null 2>&1 && pass "state is archived after down" || fail "state not archived"

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: campaign dry run passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
