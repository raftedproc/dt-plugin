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
for id in live-300-a live-600-a drain-a bench-drain-a placement-dedicated after-placement-a; do
  st=$(awk -F'\t' -v k="step:$id" '$1==k{print $2}' "$CDIR/state.tsv")
  expect "step $id is done" "$st" "done"
done
statout=$("$CAMP" local status 2>&1)
printf '%s\n' "$statout" | grep -q '^steps=6/6' && pass "status reports 6/6 steps" || fail "status steps"
"$CAMP" local doctor > "$CDIR/doctor.txt" 2>&1
expect "doctor finds no failing check on a healthy stand" "$?" 0

CAMPAIGN_STEPS_FILE=$ROOT/bench/aws/campaign/local-collide.steps "$CAMP" local run > "$CDIR/collide.log" 2>&1
expect "a bench-role step that opens its own metrics window is caught (rc 31)" "$?" 31
grep -q 'no open window' "$CDIR/logs/bench-collide-a-a1.log" && pass "the double window is the reported cause" || fail "collision cause not in the log"

CAMPAIGN_STEPS_FILE=$ROOT/bench/aws/campaign/local-stale.steps "$CAMP" local run > "$CDIR/stale.log" 2>&1
expect "a placement change without re-installing the metrics targets stops the next gate (rc 30)" "$?" 30
grep -q 'scrape target' "$CDIR/logs/after-stale-a-a1.log.gate" && pass "the gate names the stale scrape target" || fail "stale target not named"

"$CAMP" local down > /dev/null 2>&1
expect "down phase" "$?" 0
ls "$CDIR"/state.tsv.destroyed.* > /dev/null 2>&1 && pass "state is archived after down" || fail "state not archived"

rm -rf "$CDIR" "$ROOT/local/artifacts/aws/$WS/bench"
mkdir -p "$CDIR"
CAMPAIGN_FAIL_AT=live-300-a "$CAMP" local all > "$CDIR/all1.log" 2>&1
expect "all: a failing step ends the campaign with rc 40" "$?" 40
[ -f "$CDIR/attention" ] && pass "all: the failure leaves an attention note instead of destroying the stand" || fail "all: no attention note"
grep -q '^grace 180' "$ROOT/local/artifacts/aws/$WS/fake-calls.log" && pass "all: the failure asks the stand for the 180 minute grace period" || fail "all: grace was not requested"
[ -f "$ROOT/local/artifacts/aws/$WS/stand.env" ] && pass "all: the stand is still up for the grace period" || fail "all: the stand was torn down at once"
statout=$("$CAMP" local status 2>&1)
printf '%s\n' "$statout" | grep -q 'phase ended' && pass "status shows the attention note" || fail "status hides the attention note"
"$CAMP" local all > "$CDIR/all2.log" 2>&1
expect "all: the second run resumes and finishes" "$?" 0
[ ! -f "$ROOT/local/artifacts/aws/$WS/stand.env" ] && pass "all: the stand is torn down after a successful run" || fail "all: stand left up"
[ ! -f "$CDIR/attention" ] && pass "all: the attention note is gone after the resume" || fail "all: stale attention note"

rm -rf "$CDIR" "$ROOT/local/artifacts/aws/$WS/bench"
mkdir -p "$CDIR"
for ph in preflight up provision metrics; do "$CAMP" local "$ph" > /dev/null 2>&1 || fail "phase $ph (ceiling scenario)"; done
CAMPAIGN_STEPS_FILE=$ROOT/bench/aws/campaign/local-ceiling.steps "$CAMP" local run > "$CDIR/ceil.log" 2>&1
expect "a rate above the source ceiling ends the step with a verdict, not a failure (rc 0)" "$?" 0
grep -q 'ceiling' "$CDIR/state.tsv" && pass "the ceiling is recorded as the verdict of the step" || fail "no ceiling verdict: $(tail -3 "$CDIR/ceil.log")"
"$CAMP" local stop > /dev/null
"$CAMP" local run > "$CDIR/stop.log" 2>&1
expect "stop ends the run phase at the next step boundary (rc 50)" "$?" 50
[ ! -e "$CDIR/stop" ] && pass "the stop request is consumed" || fail "stop file left behind"
"$CAMP" local down > /dev/null 2>&1

rm -rf "$CDIR" "$ROOT/local/artifacts/aws/$WS/bench"
mkdir -p "$CDIR"
CAMPAIGN_FORCE_INVALID=bench-drain-a "$CAMP" local all > "$CDIR/inv.log" 2>&1
expect "all: a step that stays invalid ends with rc 3" "$?" 3
[ -f "$ROOT/local/artifacts/aws/$WS/stand.env" ] && pass "all: invalid steps keep the stand for the grace period instead of destroying it" || fail "all: the stand was destroyed after an invalid step"
"$CAMP" local down > /dev/null 2>&1

for failing in preflight awscheck quota credcheck; do
  rm -rf "$CDIR"
  mkdir -p "$CDIR"
  FAKE_FAIL=$failing CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local preflight > "$CDIR/pf.log" 2>&1
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q "phase:preflight	failed" "$CDIR/state.tsv"; then pass "a failing '$failing' check fails the preflight phase (rc $rc)"; else fail "a failing '$failing' check was ignored by the preflight (rc $rc)"; fi
done
rm -rf "$CDIR"
mkdir -p "$CDIR"
CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local preflight > /dev/null 2>&1
expect "the preflight passes when every check passes" "$?" 0
CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local up > /dev/null 2>&1
FAKE_FAIL=ensure CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local provision > "$CDIR/ens.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then pass "a failing ensure fails the provision phase"; else fail "a failing ensure was ignored by provision"; fi
FAKE_FAIL=down CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local down > "$CDIR/down.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && ! ls "$CDIR"/state.tsv.destroyed.* > /dev/null 2>&1; then pass "a failing down is not recorded as destroyed"; else fail "a failing down was ignored (rc $rc)"; fi
CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local down > /dev/null 2>&1
expect "down succeeds when the stand is destroyed" "$?" 0
CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local up > /dev/null 2>&1
FAKE_LEFTOVERS=1 SWEEP_POLL_TRIES=1 SWEEP_POLL_S=1 timeout 120 env CAMPAIGN_NO_AWS=0 CDC_BENCH_AWS_ACCOUNT=000000000000 "$CAMP" local down > /dev/null 2>&1
grep -q '^sweep' "$ROOT/local/artifacts/aws/$WS/fake-calls.log" && pass "down sweeps by exact tag when resources are left" || fail "down did not sweep leftover resources"

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: campaign dry run passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
