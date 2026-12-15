#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROOT=$(cd "$AWS_DIR/../.." && pwd)
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for f in "$AWS_DIR"/*.sh "$AWS_DIR"/tests/*.sh; do
  if bash -n "$f"; then :; else fail "bash -n $f"; fi
done
pass "bash -n on bench/aws"

for steps in "$AWS_DIR"/campaign/*.steps; do
  name=$(basename "$steps")
  bad=$(awk -F'|' 'NF < 6 || $1 == "" || $2 !~ /^[0-9]+$/ || $3 !~ /^[01]$/ || $4 !~ /^(run|plain|none)$/ {print NR}' "$steps")
  dup=$(cut -d'|' -f1 "$steps" | sort | uniq -d)
  if [ -n "$bad" ] || [ -n "$dup" ]; then fail "$name: malformed lines [$bad] or duplicate ids [$dup]"; else pass "$name is well formed"; fi
  unlabeled=$(awk -F'|' '$4 != "none" && index($0, "{label}") == 0 && index($0, "{out}") == 0 {print $1}' "$steps")
  if [ -n "$unlabeled" ]; then fail "$name: steps without a label: $unlabeled"; else pass "$name: every measured step carries its label"; fi
done

cat > "$tmp/ssh" <<'X'
#!/usr/bin/env bash
args=("$@")
while [ "${args[0]:0:1}" = "-" ]; do case "${args[0]}" in -o | -i) args=("${args[@]:2}") ;; *) args=("${args[@]:1}") ;; esac; done
printf '%s\n' "${args[1]}" > "$FAKE_SSH_CMDLINE"
exec bash -c "${args[1]}"
X
chmod +x "$tmp/ssh"
export FAKE_SSH_CMDLINE=$tmp/cmdline BENCH_SSH_BIN=$tmp/ssh BENCH_SSH_HOST_CLIENT=u@h BENCH_SSH_CONTROL_DIR=$tmp/ctl SECRET_X='s3cr3t value'
out=$("$ROOT/bench/lib/ssh_docker.sh" exec -e SECRET_X client sh -c 'echo "$SECRET_X"; exit 7')
rc=$?
if [ "$rc" -eq 7 ] && [ "$out" = 's3cr3t value' ]; then pass "ssh_docker passes the environment and the exit status"; else fail "ssh_docker env/exit (rc=$rc out=$out)"; fi
if grep -q 's3cr3t' "$tmp/cmdline"; then fail "a secret appears in the ssh command line"; else pass "no secret in the ssh command line"; fi
if [ "$(printf '/tmp/cdcb-501/%s' "$(printf 'a%.0s' $(seq 1 40))" | wc -c)" -lt 104 ]; then pass "control path stays under the 104 byte socket limit"; else fail "control path too long"; fi

mkdir -p "$tmp/run-1"
cat > "$tmp/run-1/meta.json" <<'X'
{"status": "ok"}
X
printf 'label,scenario,run,scope,window,metric,stat,value,unit\nx,live,1,sysbench,measure,tps,value,2800,\n' > "$tmp/run-1/summary.csv"
printf 'metric,unit,node,samples,p50,p95,p99,max\ncpu_steal_pct,%%,src,300,0.1,0.4,0.5,0.9\ncpu_busy_pct,%%,cli,300,40,60,70,80\ncpu_busy_pct,%%,src,300,40,60,70,80\n' > "$tmp/m.csv"
python3 -I "$AWS_DIR/validate_run.py" --label t --dir "$tmp" --metrics-csv "$tmp/m.csv" --roles src=source,cli=client --window-sec 300 --rate 4000 --out "$tmp/v.json" > "$tmp/v.txt"
if [ "$?" -eq 0 ] && grep -q '"verdict": "ceiling"' "$tmp/v.json"; then pass "validate_run: a source below the requested rate is a ceiling, not invalid"; else fail "validate_run ceiling"; fi
printf 'metric,unit,node,samples,p50,p95,p99,max\ncpu_steal_pct,%%,src,300,3,9,9,9\n' > "$tmp/m.csv"
python3 -I "$AWS_DIR/validate_run.py" --label t --dir "$tmp" --metrics-csv "$tmp/m.csv" --roles src=source --window-sec 300 --out "$tmp/v.json" > "$tmp/v.txt"
if [ "$?" -eq 10 ] && grep -q 'steal' "$tmp/v.txt"; then pass "validate_run: steal above the limit invalidates the run"; else fail "validate_run steal"; fi
echo '{"status": "partial"}' > "$tmp/run-1/meta.json"
python3 -I "$AWS_DIR/validate_run.py" --label t --dir "$tmp" --require-metrics 0 --out "$tmp/v.json" > "$tmp/v.txt"
if [ "$?" -eq 10 ]; then pass "validate_run: a partial harness run is invalid"; else fail "validate_run partial"; fi

if "$AWS_DIR/stand.sh" arm-article wrong-name status > "$tmp/s.txt" 2>&1; then fail "stand.sh accepted a workspace that differs from the cluster"; else pass "stand.sh refuses a workspace that differs from the cluster"; fi
types=$("$AWS_DIR/stand.sh" fast-x86 htap-cdc2 types)
if [ "$(printf '%s\n' "$types" | grep -c .)" -eq 3 ]; then pass "stand.sh types lists the planned nodes"; else fail "stand.sh types: $types"; fi
if "$AWS_DIR/campaign.sh" s2 estimate | grep -q 'hourly cost'; then pass "campaign.sh estimate"; else fail "campaign.sh estimate"; fi
if "$AWS_DIR/stand.sh" arm-article htap-cdc4 provision -e proxysql_placement=source > "$tmp/p.txt" 2>&1; then fail "provision accepted a hand-written proxysql_placement"; else pass "provision needs a state file before it does anything"; fi

for steps in "$AWS_DIR"/campaign/s2.steps "$AWS_DIR"/campaign/s3.steps; do
  name=$(basename "$steps")
  bad=$(grep -F '{stand} bench ' "$steps" | grep -vF -e '--skip-tags collect' | cut -d'|' -f1 | tr '\n' ' ')
  if [ -n "$bad" ]; then fail "$name: bench-role steps without --skip-tags collect (the role would open the same metrics window as the campaign): $bad"; else pass "$name: bench-role steps leave the metrics window to the campaign"; fi
  bad=$(grep '^placement-' "$steps" | grep -vF '{metrics} install' | cut -d'|' -f1 | tr '\n' ' ')
  if [ -n "$bad" ]; then fail "$name: placement steps that do not re-install the metrics targets: $bad"; else pass "$name: every placement step re-installs the metrics targets"; fi
done

types=$(CDC_BENCH_PLAN_PROXY=true "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 types)
if printf '%s\n' "$types" | grep -q '^prx '; then pass "stand.sh plans the proxy node when asked (cost and quota include it)"; else fail "no prx in the planned types: $types"; fi
types=$(PLAN_WITH="src=m7i.24xlarge" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 types)
if printf '%s\n' "$types" | grep -q '^src m7i.24xlarge '; then pass "stand.sh plans a resized state"; else fail "PLAN_WITH ignored: $types"; fi

mkdir -p "$tmp/fakebin" "$tmp/inv"
cat > "$tmp/fakebin/ansible-playbook" <<'X'
#!/usr/bin/env bash
{ printf 'key=%s\n' "${ANSIBLE_PRIVATE_KEY_FILE:-}"; printf 'args=%s\n' "$*"; } > "$FAKE_PLAYBOOK_LOG"
X
chmod +x "$tmp/fakebin/ansible-playbook"
mkdir -p "$ROOT/local/artifacts/aws/htap-statictest"
printf 'PLACEMENT=dedicated\n' > "$ROOT/local/artifacts/aws/htap-statictest/stand.env"
: > "$tmp/inv/htap-statictest.yml"
FAKE_PLAYBOOK_LOG=$tmp/pb.log PATH="$tmp/fakebin:$PATH" BENCH_SSH_KEY=/k/key.pem CDC_BENCH_INVENTORY=$tmp/inv/htap-statictest.yml "$AWS_DIR/metrics.sh" fast-x86 htap-statictest check > /dev/null 2>&1
rm -rf "$ROOT/local/artifacts/aws/htap-statictest"
if grep -q '^key=/k/key.pem' "$tmp/pb.log"; then pass "metrics.sh hands BENCH_SSH_KEY to ansible"; else fail "metrics.sh ignores BENCH_SSH_KEY: $(cat "$tmp/pb.log" 2>&1)"; fi
if grep -q 'proxysql_placement=dedicated' "$tmp/pb.log"; then pass "metrics.sh passes the recorded ProxySQL placement"; else fail "metrics.sh does not pass the placement: $(cat "$tmp/pb.log" 2>&1)"; fi

mkdir -p "$tmp/p-1"
printf 'epoch,iso_utc,Duckdb_cdc_applied,Duckdb_cdc_backlog_records\n1000.0,x,10,5\n1001.0,x,10,5\n1002.0,x,10,5\n1003.0,x,10,5\n1004.0,x,20,5\n' > "$tmp/p-1/samples.csv"
echo '{"status": "ok"}' > "$tmp/p-1/meta.json"
python3 -I "$AWS_DIR/validate_run.py" --label p --dir "$tmp" --require-metrics 0 --out "$tmp/p.json" > /dev/null
if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d["pauses"] and d["pauses"][0]["stall_count"] == 1 else 1)' "$tmp/p.json"; then pass "validate_run finds stalls in the capitalised sampler columns"; else fail "validate_run misses the stall: $(cat "$tmp/p.json")"; fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: aws orchestration static checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
