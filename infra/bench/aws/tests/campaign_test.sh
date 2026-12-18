#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CAMPAIGN=${CAMPAIGN_SCRIPT:-$AWS_DIR/campaign.sh}
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
ROOTS=$tmp/state
LOG=$tmp/stand.log
mkdir -p "$ROOTS"

cat > "$tmp/stand" <<'X'
#!/usr/bin/env bash
SHAPE=$1
WS=$2
CMD=$3
shift 3
D=$CDC_BENCH_STATE_ROOT/$WS
SF=$D/stand.env
mkdir -p "$D"
case $CMD in
  script | status | types | ssh) ;;
  *) printf '%s %s\n' "$CMD" "$*" >> "$FAKE_STAND_LOG" ;;
esac
case ",${FAKE_FAIL:-}," in *",$CMD,"*) echo "fake $CMD: failing on request" >&2; exit 1 ;; esac
case $CMD in
  up)
    printf 'SHAPE=%s\nWORKSPACE=%s\nUP_AT=%s\nPLACEMENT=client\nPLACEMENT_OK=1\nPROXY=false\n' "$SHAPE" "$WS" "$(date +%s)" > "$SF"
    if [ "${FAKE_UP_LATE_FAIL:-}" = 1 ]; then echo "fake up: failing after the instances were created" >&2; exit 1; fi
    ;;
  status)
    cat "$SF" 2> /dev/null
    echo "AGE_HOURS=0"
    ;;
  down) rm -f "${SF:?}" ;;
  leftovers) [ ! -f "$SF" ] ;;
  script)
    role=$1
    case $(basename "$2") in
      node_counts.sh)
        for i in 1 2 3 4 5 6 7 8; do echo "sbtest$i=20000"; done
        ;;
      node_probe.sh)
        n=$(cat "$D/probes.$role" 2> /dev/null || echo 0)
        n=$((n + 1))
        echo "$n" > "$D/probes.$role"
        backlog=0
        load=0.10
        case ${FAKE_GATE:-}:$role:$((n % 2)) in
          backlog-fail:replica:1 | backlog-empty:replica:1) backlog=5000 ;;
          backlog-fail:replica:0) exit 1 ;;
          backlog-empty:replica:0) backlog= ;;
          load-fail:source:1 | load-empty:source:1) load=99 ;;
          load-fail:source:0) exit 1 ;;
          load-empty:source:0) load= ;;
        esac
        if [ "${FAKE_GATE:-}" = drain ] && [ "$role" = replica ] && [ "$n" -eq 1 ]; then backlog=5000; fi
        printf 'mariadb=active\nproxysql=active\nroot_free_pct=80\nsysbench=0\n'
        [ -z "$load" ] || echo "load1=$load"
        [ -z "$backlog" ] || echo "status_duckdb_cdc_backlog_records=$backlog"
        ;;
    esac
    ;;
esac
exit 0
X
chmod +x "$tmp/stand"

export CDC_BENCH_STATE_ROOT=$ROOTS FAKE_STAND_LOG=$LOG CAMPAIGN_STAND_CMD=$tmp/stand
export CAMPAIGN_NO_AWS=0 CAMPAIGN_NO_METRICS=1 CDC_BENCH_AWS_ACCOUNT=000000000000 CDC_BENCH_LOGIN_SHELL=none
export CAMPAIGN_STEPS_FILE=$tmp/x.steps GATE_POLL_S=1
export CAMPAIGN_ROLES="source replica client" CAMPAIGN_NODE_MAP="src=source,rep=replica,cli=client"
unset CAMPAIGN_FAIL_AT CAMPAIGN_FORCE_INVALID CAMPAIGN_ALLOW_UNPROVISIONED FAKE_FAIL FAKE_GATE FAKE_UP_LATE_FAIL FAIL_GRACE_MIN

camp() { "$CAMPAIGN" "$@" > "$tmp/out.txt" 2>&1; }
note() { cat "$ROOTS/$1/campaign/attention" 2> /dev/null; }
st() { awk -F'\t' -v k="$2" '$1 == k {print $2}' "$ROOTS/$1/campaign/state.tsv" 2> /dev/null; }
calls() { tr '\n' ';' < "$LOG"; }
seed() {
  local ws=$1 owner=$2 ph
  shift 2
  rm -rf "${ROOTS:?}/$ws"
  mkdir -p "$ROOTS/$ws/campaign"
  printf 'SHAPE=local\nWORKSPACE=%s\nUP_AT=%s\nPLACEMENT=client\nPLACEMENT_OK=1\nPROXY=false\n' "$ws" "$(date +%s)" > "$ROOTS/$ws/stand.env"
  for ph in "$@"; do printf 'phase:%s\tdone\t2026-01-01T00:00:00Z\t2026-01-01T00:00:01Z\t0\t1\t\n' "$ph"; done > "$ROOTS/$ws/campaign/state.tsv"
  if [ -n "$owner" ]; then printf 'campaign\towner\t2026-01-01T00:00:00Z\t\t\t0\t%s\n' "$owner" >> "$ROOTS/$ws/campaign/state.tsv"; fi
  : > "$LOG"
}

printf 'a|1|0|none|-|true\nb|1|0|none|-|true\n' > "$tmp/x.steps"

: > "$LOG"
camp local up
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^grace 180' "$LOG" && ! grep -q '^down' "$LOG" && grep -q 'campaign.sh local start provision' <<< "$(note orch)"; then
  pass "up alone ends with the 180 min grace period and a note that names the next command"
else
  fail "up alone (rc=$rc): $(calls) note: $(note orch) $(tail -3 "$tmp/out.txt")"
fi
: > "$LOG"
camp local provision
rc=$?
if [ "$rc" -eq 0 ] && [ "$(sed -n 1p "$LOG")" = "ensure 2" ] && [ "$(tail -1 "$LOG")" = "grace 180" ] && ! grep -q '^down' "$LOG" && grep -q 'campaign.sh local start metrics' <<< "$(note orch)"; then
  pass "provision alone restores the full lifetime first and ends with the grace period again"
else
  fail "provision alone (rc=$rc): $(calls) note: $(note orch)"
fi
: > "$LOG"
PROVISION_ARGS="-e @vars/source_fast_disk.yml" camp local provision --redo
rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'provision --placement client -e @vars/fixture_fast.yml -e @vars/source_fast_disk.yml' "$LOG"; then
  pass "the fast fixture vars come first and PROVISION_ARGS of the conf follow as separate arguments"
else
  fail "provision with PROVISION_ARGS (rc=$rc): $(calls)"
fi
: > "$LOG"
FIXTURE_FAST=0 PROVISION_ARGS="-e @vars/source_fast_disk.yml" camp local provision --redo
rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'provision --placement client -e @vars/source_fast_disk.yml' "$LOG" && ! grep -q fixture_fast "$LOG"; then
  pass "FIXTURE_FAST=0 keeps the original dump path: no fast fixture vars reach provision"
else
  fail "provision with FIXTURE_FAST=0 (rc=$rc): $(calls)"
fi
: > "$LOG"
camp local metrics
rc=$?
if [ "$rc" -eq 0 ] && [ "$(tail -1 "$LOG")" = "grace 180" ] && grep -q 'campaign.sh local start run' <<< "$(note orch)"; then
  pass "metrics alone ends with the grace period and points at run"
else
  fail "metrics alone (rc=$rc): $(calls) note: $(note orch)"
fi
: > "$LOG"
camp local run --to a
rc=$?
if [ "$rc" -eq 0 ] && [ "$(st orch step:a)" = "done" ] && [ -z "$(st orch step:b)" ] && [ "$(tail -1 "$LOG")" = "grace 180" ] && ! grep -q '^down' "$LOG" \
  && grep -q '1 step(s) still to do' <<< "$(note orch)" && grep -q 'campaign.sh local start run' <<< "$(note orch)"; then
  pass "a run cut short by --to keeps the stand for the grace period and says how many steps are left"
else
  fail "run --to (rc=$rc): $(calls) note: $(note orch)"
fi
: > "$LOG"
camp local run --keep
rc=$?
if [ "$rc" -eq 0 ] && [ "$(st orch step:b)" = "done" ] && ! grep -q '^grace\|^down' "$LOG" && [ -f "$ROOTS/orch/stand.env" ] && grep -q -- '--keep: no teardown and no grace period' "$tmp/out.txt"; then
  pass "run --keep finishes the steps and neither destroys the stand nor shortens its lifetime"
else
  fail "run --keep (rc=$rc): $(calls) $(tail -3 "$tmp/out.txt")"
fi
: > "$LOG"
camp local run
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^down --yes' "$LOG" && ! grep -q '^grace' "$LOG" && [ ! -f "$ROOTS/orch/stand.env" ] && [ "$(st orch phase:down)" = "done" ] && [ -z "$(st orch step:a)" ] \
  && ls "$ROOTS/orch/campaign"/state.tsv.destroyed.* > /dev/null 2>&1 && [ ! -f "$ROOTS/orch/campaign/attention" ]; then
  pass "a resumed run with no step left destroys the stand and archives the state, as 'all' does"
else
  fail "run with nothing left (rc=$rc): $(calls) $(tail -3 "$tmp/out.txt")"
fi

seed orch local up provision metrics
CAMPAIGN_FAIL_AT=a camp local run
rc=$?
if [ "$rc" -eq 40 ] && [ "$(tail -1 "$LOG")" = "grace 180" ] && ! grep -q '^down' "$LOG" && grep -q 'phase ended rc=40' <<< "$(note orch)" && grep -q 'campaign.sh local start run' <<< "$(note orch)"; then
  pass "a failed run keeps the stand for the grace period and the note names the command to resume with"
else
  fail "failed run (rc=$rc): $(calls) note: $(note orch)"
fi

rm -rf "${ROOTS:?}/orch"
: > "$LOG"
FAKE_FAIL=provision camp local all
rc=$?
if [ "$rc" -ne 0 ] && [ "$(tail -1 "$LOG")" = "grace 180" ] && ! grep -q '^down' "$LOG" && grep -q 'campaign.sh local start all' <<< "$(note orch)"; then
  pass "'all' that fails in provision keeps the stand for the grace period and the note names 'all', not 'run'"
else
  fail "all failing in provision (rc=$rc): $(calls) note: $(note orch)"
fi
: > "$LOG"
camp local all
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^provision' "$LOG" && grep -q '^down --yes' "$LOG" && ! grep -q '^grace' "$LOG" && [ ! -f "$ROOTS/orch/stand.env" ] && [ "$(st orch phase:down)" = "done" ]; then
  pass "'all' resumed after the fix runs the rest and destroys the stand"
else
  fail "all resumed (rc=$rc): $(calls) $(tail -3 "$tmp/out.txt")"
fi

rm -rf "${ROOTS:?}/orch"
: > "$LOG"
FAKE_FAIL=up camp local up
rc=$?
if [ "$rc" -ne 0 ] && ! grep -q '^grace\|^down' "$LOG"; then pass "a failed up that created nothing has nothing to arm or destroy"; else fail "up failing early (rc=$rc): $(calls)"; fi
rm -rf "${ROOTS:?}/orch"
: > "$LOG"
FAKE_UP_LATE_FAIL=1 camp local up
rc=$?
if [ "$rc" -ne 0 ] && [ "$(tail -1 "$LOG")" = "grace 180" ] && grep -q 'campaign.sh local start up' <<< "$(note orch)"; then pass "a failed up that left machines behind gets the grace period and points back at up"; else fail "up failing late (rc=$rc): $(calls) note: $(note orch)"; fi
rm -rf "${ROOTS:?}/orch"
: > "$LOG"
FAKE_UP_LATE_FAIL=1 FAKE_FAIL=grace camp local up
rc=$?
if [ "$rc" -ne 0 ] && grep -q '^down --yes' "$LOG" && [ ! -f "$ROOTS/orch/stand.env" ]; then pass "when the grace period cannot be armed after a failed up, what was created is destroyed"; else fail "up failing late without grace (rc=$rc): $(calls)"; fi

printf 'long|600|0|none|-|true\na|1|0|none|-|true\n' > "$tmp/x.steps"
seed orch local up provision metrics
camp local run --keep --skip long
rc=$?
if [ "$rc" -eq 0 ] && [ "$(st orch step:long)" = skipped ] && [ "$(st orch step:a)" = "done" ]; then pass "a step skipped with --skip is not counted against the remaining lifetime"; else fail "run --skip long (rc=$rc): $(tail -3 "$tmp/out.txt")"; fi
seed orch local up provision metrics
camp local run --keep --from a
rc=$?
if [ "$rc" -eq 0 ] && [ -z "$(st orch step:long)" ] && [ "$(st orch step:a)" = "done" ]; then pass "a step before --from is not counted against the remaining lifetime"; else fail "run --from a (rc=$rc): $(tail -3 "$tmp/out.txt")"; fi
seed orch local up provision metrics
camp local run --keep
rc=$?
if [ "$rc" -eq 51 ] && grep -q 'TIME BUDGET: step long' "$tmp/out.txt"; then pass "a step that does run and does not fit the lifetime still ends the phase with code 51"; else fail "run with the long step (rc=$rc): $(tail -3 "$tmp/out.txt")"; fi

printf 'g|1|0|run|metrics=0|true\n' > "$tmp/x.steps"
gate_case() {
  local mode=$1 text=$2 what=$3 rc
  seed orch local up provision metrics
  FAKE_GATE=$mode camp local run --keep
  rc=$?
  if [ "$rc" -eq 30 ] && grep -q "$text" "$ROOTS/orch/campaign/logs/g-a1.log.gate" && [ "$(st orch step:g)" = failed ]; then pass "$what"; else fail "gate $mode (rc=$rc): $(cat "$ROOTS/orch/campaign/logs/g-a1.log.gate" 2>&1)"; fi
}
gate_case backlog-fail 'GATE FAIL: the replica stopped answering while its CDC backlog' "gate: a replica that stops answering while its backlog drains fails the gate"
gate_case backlog-empty 'GATE FAIL: the replica no longer reports its CDC backlog' "gate: a probe without the backlog value fails the gate instead of counting as drained"
gate_case load-fail 'GATE FAIL: source stopped answering while the gate waited for its load average' "gate: a node that stops answering while its load falls fails the gate"
gate_case load-empty 'GATE FAIL: source no longer reports its load average' "gate: a probe without the load value fails the gate"
seed orch local up provision metrics
FAKE_GATE=drain camp local run --keep
if grep -q 'waiting for the CDC backlog (5000 records)' "$ROOTS/orch/campaign/logs/g-a1.log.gate" && grep -q '^GATE PASS' "$ROOTS/orch/campaign/logs/g-a1.log.gate"; then pass "gate: a backlog that drains on the next probe still passes"; else fail "gate drain: $(cat "$ROOTS/orch/campaign/logs/g-a1.log.gate" 2>&1)"; fi

printf 'a|1|0|none|-|true\n' > "$tmp/x.steps"
rm -rf "${ROOTS:?}/htap-cdc4"
: > "$LOG"
camp s2 up --keep
rc=$?
[ "$rc" -eq 0 ] || fail "s2 up (rc=$rc): $(tail -3 "$tmp/out.txt")"
: > "$LOG"
refused=0
for c in "s2f status" "s2f steps" "s2f run" "s2q provision" "s2q all" "s2f reset a" "s2f archive" "s2q adopt"; do
  # shellcheck disable=SC2086
  camp $c
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q "holds the state of campaign 's2'" "$tmp/out.txt" && grep -q 'campaign.sh s2 down' "$tmp/out.txt" && grep -q 'campaign.sh s2 archive' "$tmp/out.txt" && [ ! -s "$LOG" ]; then refused=$((refused + 1)); else fail "'$c' on the state of s2 (rc=$rc): $(tail -2 "$tmp/out.txt") $(calls)"; : > "$LOG"; fi
done
if [ "$refused" -eq 8 ]; then pass "campaigns that share the workspace refuse to read or continue the state of s2 and say how to finish, destroy or archive it"; fi
camp s2 status
rc=$?
camp s2f estimate
rc2=$?
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ]; then pass "the owner still sees its status, and estimate of another campaign needs no state"; else fail "s2 status / s2f estimate: $(tail -3 "$tmp/out.txt")"; fi
camp s2 archive
rc=$?
if [ "$rc" -eq 0 ] && ls "$ROOTS/htap-cdc4/campaign"/state.tsv.archived.* > /dev/null 2>&1 && [ ! -s "$ROOTS/htap-cdc4/campaign/state.tsv" ] && [ -f "$ROOTS/htap-cdc4/stand.env" ] && grep -q 'still recorded as up' "$tmp/out.txt" && ! grep -qv '^count' "$LOG"; then
  pass "archive sets the state aside, leaves the stand alone and says it is still up"
else
  fail "s2 archive (rc=$rc): $(tr "\n" " " < "$tmp/out.txt") calls=[$(calls | tr "\n" " ")] stand=[$(ls "$ROOTS/htap-cdc4" 2>&1 | tr '\n' ' ')] campaign=[$(ls "$ROOTS/htap-cdc4/campaign" 2>&1 | tr '\n' ' ')] events=[$(tail -5 "$ROOTS/htap-cdc4/campaign/events.log" 2>&1 | tr '\n' ';')]"
fi
camp s2f up --keep
rc=$?
camp s2 status
rc2=$?
if [ "$rc" -eq 0 ] && [ "$rc2" -ne 0 ] && grep -q "holds the state of campaign 's2f'" "$tmp/out.txt"; then pass "after the archive another campaign takes the workspace over and the first one is refused in turn"; else fail "s2f after the archive (rc=$rc): $(tail -2 "$tmp/out.txt")"; fi
: > "$LOG"
camp s2q down
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^down --yes' "$LOG" && [ ! -f "$ROOTS/htap-cdc4/stand.env" ] && [ "$(st htap-cdc4 phase:down)" = "done" ] && [ -z "$(st htap-cdc4 campaign)" ]; then
  pass "down works from any campaign of the workspace (the stand is the same) and frees the workspace"
else
  fail "s2q down on the state of s2f (rc=$rc): $(calls) $(tail -3 "$tmp/out.txt")"
fi

seed orch "" up provision metrics
camp local run --keep
rc=$?
if [ "$rc" -ne 0 ] && grep -q 'does not say which campaign wrote it' "$tmp/out.txt" && grep -q 'campaign.sh local adopt' "$tmp/out.txt" && [ ! -s "$LOG" ]; then pass "a state file from before the owner record is not continued silently"; else fail "run on an ownerless state (rc=$rc): $(tail -2 "$tmp/out.txt")"; fi
camp local status
rc=$?
camp local adopt
rc2=$?
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ] && [ "$(st orch campaign)" = owner ]; then pass "its status can still be read, and adopt claims it"; else fail "status/adopt on an ownerless state: $(tail -2 "$tmp/out.txt")"; fi
camp local run --keep
rc=$?
if [ "$rc" -eq 0 ] && [ "$(st orch step:a)" = "done" ]; then pass "after adopt the campaign continues"; else fail "run after adopt (rc=$rc): $(tail -3 "$tmp/out.txt")"; fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: campaign.sh checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
