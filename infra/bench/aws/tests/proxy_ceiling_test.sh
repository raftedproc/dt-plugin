#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }

tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT

cat > "$tmp/stand" <<'X'
#!/usr/bin/env bash
shift 2
cmd=$1
shift
printf '%s %s\n' "$cmd" "$*" >> "$FAKE_LOG"
[ "$cmd" = harness ] || exit 0
rate= label= scen=
while [ $# -gt 0 ]; do
  case $1 in
    --rate) rate=$2; shift 2 ;;
    --label) label=$2; shift 2 ;;
    --scenario) scen=$2; shift 2 ;;
    *) shift ;;
  esac
done
cap=$FAKE_CAP_A
[ "$scen" = b ] && cap=$FAKE_CAP_B
tps=$rate
[ "$rate" -gt "$cap" ] && tps=$cap
mkdir -p "$FAKE_BENCH/$label/run-1"
printf '    transactions:                        %s (%s.50 per sec.)\n' "$((tps * 120))" "$tps" > "$FAKE_BENCH/$label/run-1/sysbench-measure.txt"
printf '         95th percentile:                        %s.25\n' "$((rate / 100))" >> "$FAKE_BENCH/$label/run-1/sysbench-measure.txt"
[ "$rate" = "$FAKE_RC_RATE" ] && [ "$scen" = b ] && exit 3
exit 0
X
cat > "$tmp/metrics" <<'X'
#!/usr/bin/env bash
printf 'metrics %s\n' "$*" >> "$FAKE_LOG"
X
chmod +x "$tmp/stand" "$tmp/metrics"

mkdir -p "$tmp/bench"
export FAKE_LOG=$tmp/calls.log FAKE_BENCH=$tmp/bench FAKE_CAP_A=9000 FAKE_CAP_B=3500 FAKE_RC_RATE=none
OUT=$tmp/bench/ceil-a1 RATES="2000 3000 4000 5000" STAND_CMD=$tmp/stand "$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 -- "$tmp/metrics" extra > "$tmp/out.txt" 2>&1
rc=$?
[ "$rc" -eq 0 ] && pass "a ramp that hits the ceiling exits 0" || fail "exit code $rc: $(tail -5 "$tmp/out.txt")"
rows=$(tail -n +2 "$tmp/bench/ceil-a1/summary.tsv" | cut -f1,2 | tr '\t\n' ': ')
[ "$rows" = "2000:a 2000:b 3000:a 3000:b 4000:a 4000:b " ] && pass "the ramp stops after the first rate a scenario misses" || fail "rows: $rows"
line=$(awk -F'\t' '$1==4000 && $2=="b"' "$tmp/bench/ceil-a1/summary.tsv")
[ "$line" = $'4000\tb\t3500.50\t40.25\t0' ] && pass "summary carries delivered tx/s and p95" || fail "summary line: $line"
grep -q '^metrics extra mark ceil-a1-r3000-b start$' "$FAKE_LOG" && grep -q '^metrics extra report ceil-a1-r3000-b$' "$FAKE_LOG" \
  && pass "every run gets its own metrics window through the given metrics command" || fail "marks: $(grep metrics "$FAKE_LOG" | head -3)"
order=$(grep 'ceil-a1-r2000-a' "$FAKE_LOG" | awk '{print ($1 == "metrics" ? $3 "-" $5 : $1)}' | tr '\n' ' ')
[ "$order" = "mark-start harness mark-end report- " ] && pass "the window wraps the harness run" || fail "order: $order"
grep -q -- '--threads 256 .*--label ceil-a1-r2000-a' "$FAKE_LOG" && pass "default 256 client threads" || fail "threads: $(grep harness "$FAKE_LOG" | head -1)"

: > "$FAKE_LOG"
export FAKE_CAP_B=9000 FAKE_RC_RATE=3000
OUT=$tmp/bench/ceil-a2 RATES="2000 3000 4000" SCENARIOS=b STAND_CMD=$tmp/stand "$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 -- "$tmp/metrics" > "$tmp/out.txt" 2>&1
rc=$?
[ "$rc" -eq 3 ] && pass "a failed harness run is reported in the exit code" || fail "exit code $rc"
[ "$(tail -n +2 "$tmp/bench/ceil-a2/summary.tsv" | wc -l)" -eq 3 ] && pass "a failed run that delivered its rate does not stop the ramp" || fail "$(cat "$tmp/bench/ceil-a2/summary.tsv")"
grep -q 'scenario a' "$FAKE_LOG" && fail "scenario a ran although SCENARIOS=b" || pass "SCENARIOS limits the scenarios"

OUT=$tmp/bench/ceil-a3 RATES="2000 x" STAND_CMD=$tmp/stand "$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 -- "$tmp/metrics" > /dev/null 2>&1
[ "$?" -eq 2 ] && pass "a bad rate is a usage error" || fail "bad rate accepted"
"$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 > /dev/null 2>&1
[ "$?" -eq 2 ] && pass "a missing metrics command is a usage error" || fail "missing metrics command accepted"

cat > "$tmp/mfail" <<'X'
#!/usr/bin/env bash
[ "$1" = mark ] && exit 1
exit 0
X
chmod +x "$tmp/mfail"
: > "$FAKE_LOG"
OUT=$tmp/bench/ceil-a4 RATES="2000" STAND_CMD=$tmp/stand "$AWS_DIR/proxy_ceiling.sh" arm-article htap-cdc4 -- "$tmp/mfail" > /dev/null 2>&1
rc=$?
[ "$rc" -eq 31 ] && ! grep -q harness "$FAKE_LOG" && pass "no load runs without a metrics window" || fail "metrics failure: rc $rc"

[ "$FAILED" -eq 0 ] || exit 1
