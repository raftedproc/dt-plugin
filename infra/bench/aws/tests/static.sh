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
cat > "$tmp/ssh-args" <<'X'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FAKE_SSH_ARGS"
X
chmod +x "$tmp/ssh-args"
FAKE_SSH_ARGS=$tmp/argv BENCH_SSH_BIN=$tmp/ssh-args BENCH_SSH_HOST_CLIENT=u@h env -u BENCH_SSH_CONTROL_DIR "$ROOT/bench/lib/ssh_docker.sh" exec client true > /dev/null 2>&1
ctlpath=$(sed -n 's/^ControlPath=//p' "$tmp/argv" | head -1)
resolved=${ctlpath/\%C/0123456789012345678901234567890123456789}
if [ -n "$ctlpath" ] && [ "${#resolved}" -lt 104 ]; then pass "the control path that ssh_docker really builds fits the 104 byte socket limit (${#resolved})"; else fail "control path '$ctlpath' resolves to ${#resolved} bytes"; fi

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
mkdir -p "$tmp/st/htap-cdc4" "$tmp/inv"
printf 'SHAPE=arm-article\nWORKSPACE=htap-cdc4\nCLUSTER=htap-cdc4\nREGION=us-east-1\nUP_AT=1\nPLACEMENT=client\nPLACEMENT_OK=1\nPROXY=false\n' > "$tmp/st/htap-cdc4/stand.env"
: > "$tmp/inv/htap-cdc4.yml"
CDC_BENCH_STATE_ROOT=$tmp/st CDC_BENCH_INVENTORY_DIR=$tmp/inv "$AWS_DIR/stand.sh" arm-article htap-cdc4 provision -e proxysql_placement=source > "$tmp/p.txt" 2>&1
if grep -q 'do not pass proxysql_placement' "$tmp/p.txt"; then pass "provision refuses a hand-written proxysql_placement"; else fail "the placement guard was not reached: $(head -3 "$tmp/p.txt")"; fi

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

cat > "$tmp/fakebin/aws" <<'X'
#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_AWS_LOG"], "a") as f:
    f.write(" ".join(args) + "\n")
rows = [l.split() for l in open(os.environ["FAKE_AWS_DB"]) if l.strip()]
flt = {}
i = 0
while i < len(args):
    if args[i] == "--filters":
        i += 1
        while i < len(args) and not args[i].startswith("--"):
            k, _, v = args[i].partition(",Values=")
            flt[k.replace("Name=", "")] = v.split(",")
            i += 1
        continue
    i += 1
if "sts" in args:
    print("000000000000")
    sys.exit(0)
if "configure" in args and "list" in args:
    print("      access_key     ****************ABCD %s" % os.environ.get("FAKE_CRED_TYPE", "env"))
    sys.exit(0)
if "configure" in args:
    sys.exit(1)
if "cloudwatch" in args:
    if os.environ.get("FAKE_CW"):
        print(os.environ["FAKE_CW"])
        sys.exit(0)
    sys.exit(1)
if "service-quotas" in args:
    print(os.environ.get("FAKE_QUOTA", "256"))
    sys.exit(0)
if "terminate-instances" in args or "delete-volume" in args:
    sys.exit(0)
query = args[args.index("--query") + 1] if "--query" in args else ""
if "describe-instances" in args:
    sel = [r for r in rows if r[2] in flt.get("instance-state-name", [r[2]]) and ("tag:cluster" not in flt or r[3] in flt["tag:cluster"])]
    if "length(" in query:
        print(len(sel))
        sys.exit(0)
    for r in sel:
        if "Tags" in query:
            print(r[0], r[3])
        elif "InstanceType" in query and "InstanceId" in query:
            print(r[0], r[1], r[2], "t")
        else:
            print(r[1])
sys.exit(0)
X
chmod +x "$tmp/fakebin/aws"
cat > "$tmp/aws.db" <<'X'
i-own1 m7i.8xlarge running htap-cdc2
i-twin1 m8g.4xlarge running twin-y
i-twin2 m8g.4xlarge running twin-y
i-twin3 m8g.4xlarge running twin-y
i-twin4 c8g.8xlarge running twin-y
i-twin5 c7i.4xlarge running twin-y-drv
X
export FAKE_AWS_DB=$tmp/aws.db FAKE_AWS_LOG=$tmp/aws.log
: > "$tmp/aws.log"
out=$(env -u CDC_BENCH_AWS_ACCOUNT PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 sweep --yes 2>&1)
if [ "$?" -ne 0 ] && grep -q 'CDC_BENCH_AWS_ACCOUNT' <<< "$out" && [ ! -s "$tmp/aws.log" ]; then pass "sweep refuses to run without the account pin and calls nothing"; else fail "sweep without CDC_BENCH_AWS_ACCOUNT: $out"; fi
out=$(CDC_BENCH_AWS_ACCOUNT=111111111111 PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 sweep --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -Eq 'describe|terminate|delete' "$tmp/aws.log"; then pass "sweep touches nothing when the credentials belong to another account than the pin"; else fail "sweep in a foreign account: $out $(cat "$tmp/aws.log")"; fi
export CDC_BENCH_AWS_ACCOUNT=000000000000
: > "$tmp/aws.log"
out=$(PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 sweep --yes 2>&1)
if grep -q 'i-twin' "$tmp/aws.log" && grep -E 'terminate-instances' "$tmp/aws.log" | grep -q 'i-twin'; then fail "sweep terminated an instance of another cluster"; else pass "sweep terminates only instances whose cluster tag equals ours"; fi
if grep -E 'terminate-instances' "$tmp/aws.log" | grep -q 'i-own1'; then pass "sweep does terminate our own instance"; else fail "sweep skipped our own instance: $out"; fi
out=$(PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 leftovers 2>&1)
if printf '%s\n' "$out" | grep -q 'i-twin'; then fail "leftovers lists a foreign instance as ours"; else pass "leftovers lists only our own instances"; fi
out=$(PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 count 2>&1)
if printf '%s\n' "$out" | grep -q 'instances=1 '; then pass "count sees one instance of ours among six"; else fail "count: $out"; fi
if grep -E 'describe-(instances|volumes|security-groups)' "$tmp/aws.log" | grep -v 'Name=instance-state-name,Values=pending,running,stopping,stopped --query .Reservations\[\].Instances\[\].InstanceType' | grep -v 'tag:cluster,Values=htap-cdc2' | grep -q .; then fail "an AWS query is not restricted to our cluster tag value"; else pass "every AWS query is restricted to the exact cluster tag value (the quota count is the only account-wide one)"; fi
out=$(FAKE_QUOTA=200 PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 quota --with src=m7i.24xlarge 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q 'other clusters in the account occupy 96'; then pass "quota subtracts the vCPUs of foreign instances (96) and fails when the peak does not fit"; else fail "quota with foreign instances (rc=$rc): $out"; fi
out=$(FAKE_QUOTA=1000 PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 quota 2>&1)
if [ "$?" -eq 0 ]; then pass "quota passes when the foreign load leaves room"; else fail "quota: $out"; fi

collide=$(python3 - "$ROOT" <<'PY'
import glob, re, sys
root = sys.argv[1]
regs = set()
for f in glob.glob(root + "/ansible/**/*.yml", recursive=True):
    regs.update(re.findall(r"register:\s*(\w+)", open(f).read()))
extra = set()
for f in glob.glob(root + "/bench/aws/campaign/*.steps"):
    extra.update(re.findall(r"-e\s+(\w+)=", open(f).read()))
print(" ".join(sorted(regs & extra)))
PY
)
if [ -z "$collide" ]; then pass "no -e variable of the steps files is also a registered variable in the roles"; else fail "extra-vars override registered variables: $collide"; fi

bad=$(grep -h '^drain' "$AWS_DIR"/campaign/s2.steps "$AWS_DIR"/campaign/s3.steps | grep -vF 'files=run_*.json' | cut -d'|' -f1 | tr '\n' ' ')
if [ -z "$bad" ]; then pass "drain steps demand their result files"; else fail "drain steps without files=run_*.json: $bad"; fi

mkdir -p "$tmp/c-1/run-1" "$tmp/s-1/run-1" "$tmp/n-1"
echo '{"status": "partial", "ceiling_hit": "1"}' > "$tmp/c-1/run-1/meta.json"
python3 -I "$AWS_DIR/validate_run.py" --label c --dir "$tmp/c-1" --rate 8000 --require-metrics 0 --require-runs 1 --out "$tmp/c.json" > /dev/null
if python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["verdict"] == "ceiling" else 1)' "$tmp/c.json"; then pass "validate_run: a run that hit the source ceiling is a ceiling, not invalid"; else fail "ceiling verdict: $(cat "$tmp/c.json")"; fi
echo '{"status": "partial", "steady_flat": "0"}' > "$tmp/s-1/run-1/meta.json"
python3 -I "$AWS_DIR/validate_run.py" --label s --dir "$tmp/s-1" --require-metrics 0 --require-runs 1 --out "$tmp/s.json" > /dev/null
if python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["verdict"] == "not_flat" else 1)' "$tmp/s.json"; then pass "validate_run: a steady run that does not hold is its own verdict"; else fail "not_flat verdict: $(cat "$tmp/s.json")"; fi
python3 -I "$AWS_DIR/validate_run.py" --label n --dir "$tmp/n-1" --require-metrics 0 --require-runs 1 --out "$tmp/n.json" > /dev/null
if [ "$?" -eq 10 ]; then pass "validate_run: a run step without any harness result is invalid"; else fail "missing results accepted"; fi
python3 -I "$AWS_DIR/validate_run.py" --label n --dir "$tmp/n-1" --require-metrics 0 --require-files 'run_*.json' --out "$tmp/n.json" > /dev/null
if [ "$?" -eq 10 ]; then pass "validate_run: a role step without its result file is invalid"; else fail "missing result file accepted"; fi
mkdir -p "$tmp/r-1" && echo '{"sysbench": {"tps": 20000}}' > "$tmp/r-1/summary.json"
python3 -I "$AWS_DIR/validate_run.py" --label r --dir "$tmp/r-1" --rate 40000 --require-metrics 0 --out "$tmp/r.json" > /dev/null
if python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["verdict"] == "ceiling" else 1)' "$tmp/r.json"; then pass "validate_run: a role step that delivered half of its rate is a ceiling"; else fail "role rate: $(cat "$tmp/r.json")"; fi
mkdir -p "$tmp/h-1/run-1"
echo '{"status": "ok"}' > "$tmp/h-1/run-1/meta.json"
printf '{"event":"release","epoch":1010}\n' > "$tmp/h-1/run-1/events.jsonl"
printf 'epoch,Duckdb_cdc_applied,Duckdb_cdc_backlog_records\n1000,10,5\n1005,10,5\n1009,10,5\n1010,10,5\n1011,20,5\n1012,30,5\n' > "$tmp/h-1/run-1/samples.csv"
python3 -I "$AWS_DIR/validate_run.py" --label h --dir "$tmp/h-1" --require-metrics 0 --out "$tmp/h.json" > /dev/null
if python3 -I -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["pauses"][0]["stall_count"] == 0 else 1)' "$tmp/h.json"; then pass "validate_run: the deliberate hold before release is not a stall"; else fail "hold counted as stall: $(cat "$tmp/h.json")"; fi

mkdir -p "$tmp/sb"
printf 'FATAL: The event queue is full and only 0 workers are idle\n' > "$tmp/sb/out.txt"
(
  . "$ROOT/bench/lib/common.sh"
  export BENCH_RUN_DIR=$tmp/sb
  bench_sysbench_failed "$tmp/sb/out.txt" 8000
) > /dev/null 2>&1
rc=$?
if [ "$rc" -eq 3 ] && grep -q 'ceiling_hit=1' "$tmp/sb/meta.env"; then pass "sysbench 'event queue is full' becomes a partial run with ceiling_hit"; else fail "event queue handling (rc=$rc): $(cat "$tmp/sb/meta.env" 2>&1)"; fi
(
  . "$ROOT/bench/lib/common.sh"
  bench_replica_sql() { case $1 in SET*) return 0 ;; SHOW*) printf 'x\t%s\n' "$FAKE_NOW" ;; esac; }
  FAKE_NOW=1 bench_cdc_set duckdb_cdc_apply_hold ON \
    && FAKE_NOW=TRUE bench_cdc_set duckdb_cdc_apply_hold on \
    && FAKE_NOW=OFF bench_cdc_set duckdb_cdc_apply_hold 0 \
    && FAKE_NOW=0 bench_cdc_set duckdb_cdc_reader_max_tps 0 \
    && FAKE_NOW=500 bench_cdc_set duckdb_cdc_reader_max_tps 500 \
    && ! FAKE_NOW=0 bench_cdc_set duckdb_cdc_apply_hold ON \
    && ! FAKE_NOW=1 bench_cdc_set duckdb_cdc_reader_max_tps 500
) > /dev/null 2>&1
if [ "$?" -eq 0 ]; then pass "bench_cdc_set reads 1/TRUE/ON and 0/FALSE/OFF back as the same value and still catches a different one"; else fail "bench_cdc_set read-back comparison"; fi
printf 'FATAL: some other failure\n' > "$tmp/sb/out2.txt"
(
  . "$ROOT/bench/lib/common.sh"
  export BENCH_RUN_DIR=$tmp/sb
  bench_sysbench_failed "$tmp/sb/out2.txt" 8000
) > /dev/null 2>&1
if [ "$?" -eq 1 ]; then pass "any other sysbench failure stays a hard failure"; else fail "other sysbench failures must exit 1"; fi

: > "$tmp/aws.log"
out=$(FAKE_CW="150	150" FAKE_QUOTA=1000 PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 quota 2>&1)
if printf '%s\n' "$out" | grep -q 'occupy 118' && ! grep -E 'describe-instances' "$tmp/aws.log" | grep -v 'tag:cluster,Values=htap-cdc2' | grep -q .; then pass "quota reads the account vCPU usage from the AWS/Usage metric and lists no foreign instance"; else fail "usage metric path: $out"; fi

soon=$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=30)).strftime("%Y-%m-%dT%H:%M:%SZ"))')
AWS_CREDENTIAL_EXPIRATION=$soon PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 credcheck 240 > "$tmp/cc.txt" 2>&1
if [ "$?" -ne 0 ] && grep -q 'expire in' "$tmp/cc.txt"; then pass "credcheck fails when static session credentials expire before the step"; else fail "credcheck accepted expiring credentials: $(cat "$tmp/cc.txt")"; fi
env -u AWS_CREDENTIAL_EXPIRATION FAKE_CRED_TYPE=sso PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 credcheck 240 > "$tmp/cc.txt" 2>&1
if [ "$?" -eq 0 ] && grep -q 'refreshed by the cli' "$tmp/cc.txt"; then pass "credcheck does not demand a long session from credentials the cli refreshes"; else fail "credcheck on sso credentials: $(cat "$tmp/cc.txt")"; fi
env -u AWS_CREDENTIAL_EXPIRATION FAKE_CRED_TYPE=env PATH="$tmp/fakebin:$PATH" "$AWS_DIR/stand.sh" fast-x86 htap-cdc2 credcheck 240 > "$tmp/cc.txt" 2>&1
if [ "$?" -eq 0 ] && grep -q 'unlimited' "$tmp/cc.txt"; then pass "credcheck treats an unreadable expiry as unlimited and says so"; else fail "credcheck with unknown expiry: $(cat "$tmp/cc.txt")"; fi

mkdir -p "$tmp/p-1"
printf 'epoch,iso_utc,Duckdb_cdc_applied,Duckdb_cdc_backlog_records\n1000.0,x,10,5\n1001.0,x,10,5\n1002.0,x,10,5\n1003.0,x,10,5\n1004.0,x,20,5\n' > "$tmp/p-1/samples.csv"
echo '{"status": "ok"}' > "$tmp/p-1/meta.json"
python3 -I "$AWS_DIR/validate_run.py" --label p --dir "$tmp/p-1" --require-metrics 0 --out "$tmp/p.json" > /dev/null
if python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d["pauses"] and d["pauses"][0]["stall_count"] == 1 else 1)' "$tmp/p.json"; then pass "validate_run finds stalls in the capitalised sampler columns"; else fail "validate_run misses the stall: $(cat "$tmp/p.json")"; fi

ceil=$(sed -n 's/^ *bench_partial "\(rate \$2 tx\/s .*\)"$/\1/p' "$ROOT/bench/lib/common.sh")
ceil=${ceil//\$2/8000}
ceil=${ceil//\$1//srv/bench/x/run-1/sysbench-b.txt}
grown=$(sed -n "s/^ *bench_partial '\(the backlog grew[^']*\)'$/\1/p" "$ROOT/bench/run_cdc_apply.sh")
write_meta() {
  python3 -I -c 'import json, sys; json.dump(dict(a.split("=", 1) for a in sys.argv[2:]), open(sys.argv[1], "w", encoding="utf-8"))' "$@"
}
mkdir -p "$tmp/cr-1/run-1"
write_meta "$tmp/cr-1/run-1/meta.json" status=partial ceiling_hit=1 bench_harness=bench/run_proxysql.sh "partial_reasons=$ceil"
python3 -I "$AWS_DIR/validate_run.py" --label cr --dir "$tmp/cr-1" --require-metrics 0 --require-runs 1 --out "$tmp/cr.json" > /dev/null
if [ "$?" -eq 0 ] && [ -n "$ceil" ] && grep -q '"verdict": "ceiling"' "$tmp/cr.json"; then pass "validate_run reads the ceiling reason exactly as bench/lib/common.sh writes it as the ceiling alone"; else fail "the harness ceiling reason '$ceil' is not recognised: $(cat "$tmp/cr.json" 2>&1)"; fi
write_meta "$tmp/cr-1/run-1/meta.json" status=partial steady_flat=0 bench_harness=bench/run_cdc_apply.sh "partial_reasons=$grown"
python3 -I "$AWS_DIR/validate_run.py" --label cr --dir "$tmp/cr-1" --require-metrics 0 --require-runs 1 --out "$tmp/cr.json" > /dev/null
if [ "$?" -eq 0 ] && [ -n "$grown" ] && grep -q '"verdict": "not_flat"' "$tmp/cr.json"; then pass "validate_run reads the backlog-growth reason exactly as bench/run_cdc_apply.sh writes it as not_flat alone"; else fail "the harness backlog-growth reason '$grown' is not recognised: $(cat "$tmp/cr.json" 2>&1)"; fi

mkdir -p "$tmp/pull/bin" "$tmp/pull/st"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "$FAKE_RSYNC_ARGS"\n' > "$tmp/pull/bin/rsync"
chmod +x "$tmp/pull/bin/rsync"
FAKE_RSYNC_ARGS=$tmp/pull/args PATH="$tmp/pull/bin:$PATH" CDC_BENCH_STATE_ROOT=$tmp/pull/st bash "$AWS_DIR/pull_artifacts.sh" htap-cdc4 > /dev/null 2>&1
if grep -B1 -x 'bench.env' "$tmp/pull/args" 2> /dev/null | grep -qx -- '--exclude' && [ -d "$tmp/pull/st/htap-cdc4" ]; then pass "pull_artifacts leaves bench.env (the stand's passwords) on the control machine"; else fail "pull_artifacts copies bench.env: $(tr '\n' ' ' < "$tmp/pull/args" 2>&1)"; fi

mkdir -p "$tmp/tfbin"
printf '#!/usr/bin/env bash\necho "Terraform v$FAKE_TF_VERSION"\n' > "$tmp/tfbin/terraform"
chmod +x "$tmp/tfbin/terraform"
out=$(FAKE_TF_VERSION=1.8.5 PATH="$tmp/tfbin:$PATH" bash "$AWS_DIR/preflight.sh" --shape demo 2>&1)
if grep -q '^FAIL  terraform 1.8.5 is older than 1.9.0' <<< "$out"; then pass "preflight rejects a terraform older than the 1.9.0 the envs require"; else fail "preflight with terraform 1.8.5: $(grep -i terraform <<< "$out" | head -3)"; fi
out=$(FAKE_TF_VERSION=1.9.0 PATH="$tmp/tfbin:$PATH" bash "$AWS_DIR/preflight.sh" --shape demo 2>&1)
if grep -q '^PASS  terraform 1.9.0' <<< "$out"; then pass "preflight accepts terraform 1.9.0"; else fail "preflight with terraform 1.9.0: $(grep -i terraform <<< "$out" | head -3)"; fi
need=$(sed -n 's/.*required_version *= *">= *\([0-9.]*\)".*/\1/p' "$ROOT"/terraform/envs/*/main.tf "$ROOT"/terraform/modules/bench-cluster/versions.tf | sort -u | tr '\n' ' ')
if [ "$need" = "1.9.0 " ]; then pass "every terraform env requires the version preflight checks for"; else fail "terraform envs require '$need', preflight checks for 1.9.0: change both together"; fi

DRAIN_TIMEOUT=15 bash "$AWS_DIR/tests/drain_node_test.sh" > "$tmp/drain-node.log" 2>&1 && pass "drain_node.py unit checks" || { fail "drain_node.py unit checks"; cat "$tmp/drain-node.log"; }
bash "$AWS_DIR/tests/ceiling_test.sh" > "$tmp/ceiling.log" 2>&1 && pass "ceiling_node.py and ceiling_summary.py unit checks" || { fail "ceiling_node.py and ceiling_summary.py unit checks"; cat "$tmp/ceiling.log"; }
bash "$AWS_DIR/tests/proxy_ceiling_test.sh" > "$tmp/proxy-ceiling.log" 2>&1 && pass "proxy_ceiling.sh unit checks" || { fail "proxy_ceiling.sh unit checks"; cat "$tmp/proxy-ceiling.log"; }
bash "$AWS_DIR/tests/content_check_test.sh" > "$tmp/content-check.log" 2>&1 && pass "content_check.sh unit checks" || { fail "content_check.sh unit checks"; cat "$tmp/content-check.log"; }
bash "$AWS_DIR/tests/stand_test.sh" > "$tmp/stand.log" 2>&1 && pass "stand.sh checks against fake terraform, aws and ssh (account pin, resize re-arming, watchdog identity, kept terraform variables)" || { fail "stand.sh checks against fake terraform, aws and ssh"; cat "$tmp/stand.log"; }
bash "$AWS_DIR/tests/campaign_test.sh" > "$tmp/campaign.log" 2>&1 && pass "campaign.sh checks against a fake stand (phase endings, campaign ownership, gate re-probes, time budget order)" || { fail "campaign.sh checks against a fake stand"; cat "$tmp/campaign.log"; }
bash "$AWS_DIR/tests/itest_test.sh" > "$tmp/itest.log" 2>&1 && pass "itest.sh checks against a fake stand (engine packing, what is pushed, exit status, pull after a failure, teardown)" || { fail "itest.sh checks against a fake stand"; cat "$tmp/itest.log"; }
line=$(grep '^resize-proxy|' "$AWS_DIR/campaign/s2q.steps")
case $line in
  *'resize prx=m7g.2xlarge '*'proxysql_threads=8'*'{metrics} install'*) pass "s2q: the proxy resize restarts ProxySQL with one worker per vCPU and re-installs the metrics targets" ;;
  *) fail "s2q resize step: $line" ;;
esac
est=$("$AWS_DIR/campaign.sh" s2q estimate 2>&1)
case $est in *'hourly cost of the planned stand: '[0-9]*) pass "s2q: every planned instance type has a price" ;; *) fail "s2q estimate has no price: $est" ;; esac
bash "$AWS_DIR/tests/validate_run_test.sh" > "$tmp/validate-run.log" 2>&1 && pass "validate_run.py unit checks" || { fail "validate_run.py unit checks"; cat "$tmp/validate-run.log"; }
(cd "$AWS_DIR/../../tests" && python3 -m unittest -q summarize_test) > "$tmp/summarize.log" 2>&1 && pass "summarize.py unit checks" || { fail "summarize.py unit checks"; cat "$tmp/summarize.log"; }
if ! python3 -c 'import yaml' 2> /dev/null; then
  fail "demo stand checks need PyYAML for python3 (pip install pyyaml, or run with the python3 that ansible uses)"
elif bash "$AWS_DIR/tests/demo_test.sh" > "$tmp/demo.log" 2>&1; then
  pass "demo stand checks (demo.sh)"
else
  fail "demo stand checks (demo.sh)"
  cat "$tmp/demo.log"
fi
if ! python3 -c 'import yaml, jinja2' 2> /dev/null; then
  fail "demo dashboard checks need PyYAML and Jinja2 for python3"
elif bash "$AWS_DIR/tests/demo_dashboard_test.sh" > "$tmp/dashboard.log" 2>&1; then
  pass "demo dashboard checks (grafana collector, dashboards, live load)"
else
  fail "demo dashboard checks (grafana collector, dashboards, live load)"
  cat "$tmp/dashboard.log"
fi

if python3 -I - "$AWS_DIR/../../ansible/vars/fixture_fast.yml" "$AWS_DIR/../../ansible/roles/cdc_plugin/defaults/main.yml" <<'PYEOF'
import re, sys
def flat(path):
    out = {}
    for line in open(path):
        m = re.match(r'^([a-z_]+):\s*(.+?)\s*$', line)
        if m:
            out[m.group(1)] = m.group(2)
    return out
fast, base = flat(sys.argv[1]), flat(sys.argv[2])
assert fast["cdc_plugin_snapshot_method"] == "load_data"
assert "inventory_hostname" in fast["cdc_plugin_snapshot_client"], "the snapshot pipeline must run on the replica itself"
assert int(fast["cdc_plugin_snapshot_parallel"]) > int(base["cdc_plugin_snapshot_parallel"])
assert base["cdc_plugin_snapshot_method"] == "dump", "the role default must stay on the original path"
PYEOF
then
  pass "fixture_fast.yml switches the snapshot to LOAD DATA on the replica with parallel loads while the role default keeps the dump path"
else
  fail "fixture_fast.yml or the cdc_plugin snapshot defaults"
fi

if python3 -I - "$AWS_DIR/../../ansible" <<'PYEOF'
import pathlib, sys, yaml
local_only = {"ansible.builtin.assert", "assert", "ansible.builtin.debug", "debug", "ansible.builtin.set_fact", "set_fact", "ansible.builtin.fail", "fail", "ansible.builtin.meta", "meta"}
bad = []
def walk(node, path):
    if isinstance(node, list):
        for item in node:
            walk(item, path)
        return
    if not isinstance(node, dict):
        return
    for key in ("block", "rescue", "always", "tasks", "pre_tasks", "post_tasks", "handlers"):
        if key in node:
            walk(node[key], path)
    if node.get("delegate_to") not in ("localhost", "127.0.0.1"):
        return
    if any(k in node for k in local_only):
        return
    if (node.get("vars") or {}).get("ansible_become") is not False:
        bad.append(f"{path}: {node.get('name')}")
root = pathlib.Path(sys.argv[1])
for f in sorted(list(root.glob("roles/*/tasks/*.yml")) + list(root.glob("roles/*/handlers/*.yml")) + list(root.glob("playbooks/*.yml"))):
    walk(yaml.safe_load(f.read_text()), f.relative_to(root))
if bad:
    print("\n".join(bad))
    sys.exit(1)
PYEOF
then
  pass "controller-side tasks set ansible_become false, which the become keyword cannot override against group_vars"
else
  fail "a task delegated to localhost would try sudo on the controller"
fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: aws orchestration static checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
