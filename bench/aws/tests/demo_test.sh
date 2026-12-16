#!/usr/bin/env bash
set -uo pipefail

AWS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ROOT=$(cd "$AWS_DIR/../.." && pwd)
DEMO=$AWS_DIR/demo.sh
FAILED=0
pass() { printf 'PASS  %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILED=$((FAILED + 1)); }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/state" "$tmp/inv" "$tmp/data"
LOG=$tmp/calls.log

cat > "$tmp/bin/fake-stand" <<'X'
#!/usr/bin/env bash
shape=$1 ws=$2 cmd=$3
shift 3
printf 'stand %s %s %s %s max=%s cidrs=%s profile=%s\n' "$shape" "$ws" "$cmd" "$*" "${CDC_BENCH_MAX_HOURS:-}" "${TF_VAR_grafana_cidrs:-}" "${TF_VAR_iam_instance_profile:-}" >> "$FAKE_LOG"
sf=$FAKE_STATE/$ws/stand.env
case $cmd in
  up)
    mkdir -p "$FAKE_STATE/$ws"
    printf 'SHAPE=%s\nWORKSPACE=%s\nUP_AT=%s\nWATCHDOG_DEADLINE=%s\n' "$shape" "$ws" "$(date +%s)" "$(( $(date +%s) + ${CDC_BENCH_MAX_HOURS:-0} * 3600 ))" > "$sf"
    ;;
  down) rm -f "$sf" ;;
  status) cat "$sf" 2>/dev/null || echo "no state file" ;;
esac
exit "${FAKE_STAND_RC:-0}"
X

cat > "$tmp/bin/terraform" <<'X'
#!/usr/bin/env bash
dir=$PWD
args=()
for a in "$@"; do
  case $a in -chdir=*) dir=${a#-chdir=} ;; *) args+=("$a") ;; esac
done
case $dir in /*) ;; *) dir=$PWD/$dir ;; esac
printf 'terraform %s ws=%s %s\n' "$(basename "$dir")" "${TF_WORKSPACE:-}" "${args[*]}" >> "$FAKE_LOG"
case ${args[0]} in
  output)
    [ -f "$FAKE_DATA/applied" ] || exit 1
    case ${args[2]} in
      bucket) printf '%s' "${FAKE_BUCKET:-htap-demo-data-123456789012}" ;;
      prefix) printf 'datasets' ;;
      instance_profile) printf 'htap-demo-data-node' ;;
      *) exit 1 ;;
    esac
    ;;
  workspace)
    [ "${args[1]}" = new ] || [ -f "$FAKE_DATA/applied" ] || [ -f "$FAKE_DATA/ws" ] || exit 1
    touch "$FAKE_DATA/ws"
    ;;
  plan)
    for a in "${args[@]}"; do case $a in -out=*) touch "${a#-out=}" ;; esac; done
    ;;
  apply) touch "$FAKE_DATA/applied"; rm -f "${args[@]: -1}" ;;
  destroy) rm -f "$FAKE_DATA/applied" ;;
esac
exit 0
X

cat > "$tmp/bin/aws" <<'X'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >> "$FAKE_LOG"
case " $* " in
  *" head-object "*) [ "${FAKE_DATASET:-0}" = 1 ]; exit ;;
  *" s3 cp "*)
    [ "${FAKE_DATASET:-0}" = 1 ] || exit 1
    cat <<'J'
{"schema": 1, "name": "sb8x10000000", "created_at": "2026-12-16T10:00:00Z", "cluster": "htap-demo", "mariadb_package_version": "1:13.2.1+maria~ubu2404", "duckdb_pair_tag": "2.0.1-3;duckdb-api=10", "arch": "arm64", "tables": ["sbtest1"], "table_size": 10000000, "cdc": {"bootstrap_file": "source-bin.000021", "bootstrap_position": "389"}, "parts": {"source": {"key": "datasets/sb8x10000000/x/source.tar.zst", "bytes": 12884901888}, "replica": {"key": "datasets/sb8x10000000/x/replica.tar.zst", "bytes": 4294967296}}}
J
    ;;
  *" list-objects-v2 "*) echo 17179869184 ;;
  *" list-multipart-uploads "*) echo None ;;
esac
exit 0
X

cat > "$tmp/bin/ansible-playbook" <<'X'
#!/usr/bin/env bash
printf 'playbook %s\n' "$*" >> "$FAKE_LOG"
exit "${FAKE_PLAYBOOK_RC:-0}"
X

cat > "$tmp/bin/ansible-inventory" <<'X'
#!/usr/bin/env bash
echo '{"_meta": {"hostvars": {"cli": {"ansible_host": "198.51.100.20", "ansible_user": "ubuntu"}}}, "client": {"hosts": ["cli"]}}'
X
chmod +x "$tmp/bin"/*

cat > "$tmp/secrets.yml" <<'X'
bench_password: "dummy-bench-password-123"
cdc_password: "dummy-cdc-password-1234"
monitor_password: "dummy-monitor-password-1"
proxy_admin_password: "dummy-proxy-admin-pw"
demo_password: "dummy-demo-password-123"
grafana_admin_password: "dummy-grafana-admin-pw"
grafana_viewer_password: "dummy-grafana-viewer-pw"
X
sed '/grafana_viewer_password/d' "$tmp/secrets.yml" > "$tmp/secrets-short.yml"
: > "$tmp/inv/htap-demo.yml"

export PATH="$tmp/bin:$PATH" FAKE_LOG=$LOG FAKE_STATE=$tmp/state FAKE_DATA=$tmp/data
export DEMO_STAND_CMD=$tmp/bin/fake-stand CDC_BENCH_STATE_ROOT=$tmp/state CDC_BENCH_INVENTORY_DIR=$tmp/inv
export CDC_BENCH_SECRETS=$tmp/secrets.yml CDC_BENCH_LOGIN_SHELL=none DEMO_TFVARS_SOURCE=$tmp/none
unset CDC_BENCH_LOGIN_DONE DEMO_HOURS DEMO_MAX_HOURS CDC_BENCH_MAX_HOURS
SF=$tmp/state/htap-demo/stand.env
reset() { : > "$LOG"; rm -f "$SF" "$tmp/state/htap-demo/demo.env"; }

reset
out=$("$DEMO" up --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "data-init" && ! grep -q '^stand ' "$LOG"; then pass "up refuses to start machines before the dataset store exists"; else fail "up without data-init (rc=$rc): $out"; fi

reset
"$DEMO" data-init --yes > "$tmp/o.txt" 2>&1 || fail "data-init: $(tail -3 "$tmp/o.txt")"
if grep -q '^terraform demo-data ws=htap-demo-data apply' "$LOG" && ! grep -q '^terraform demo ' "$LOG"; then pass "data-init applies only envs/demo-data in workspace htap-demo-data"; else fail "data-init calls: $(cat "$LOG")"; fi

reset
out=$(CDC_BENCH_SECRETS=$tmp/secrets-short.yml "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && printf '%s\n' "$out" | grep -q grafana_viewer_password && ! grep -q '^stand ' "$LOG"; then pass "up refuses to start without the read-only Grafana password"; else fail "missing viewer secret: $out"; fi

reset
FAKE_DATASET=1 "$DEMO" up --yes > "$tmp/o.txt" 2>&1
rc=$?
up_line=$(grep '^stand demo htap-demo up' "$LOG")
pb=$(grep '^playbook ' "$LOG")
if [ "$rc" -eq 0 ] && [ -n "$up_line" ]; then pass "up brings up the demo shape in workspace htap-demo"; else fail "up (rc=$rc): $(tail -5 "$tmp/o.txt")"; fi
case $up_line in *"max=4 "*) pass "the default lifetime of a demo stand is 4 hours" ;; *) fail "default lifetime: $up_line" ;; esac
case $up_line in *"cidrs=[] "*) pass "Grafana is closed to the internet unless a CIDR is given" ;; *) fail "grafana cidrs: $up_line" ;; esac
case $up_line in *"profile=htap-demo-data-node"*) pass "the nodes get the dataset instance profile from envs/demo-data" ;; *) fail "profile: $up_line" ;; esac
case $pb in *playbooks/demo.yml*demo_dataset_restore=true*demo_dataset_bucket=htap-demo-data-123456789012*) pass "a saved dataset is restored instead of reloaded" ;; *) fail "restore args: $pb" ;; esac
case $pb in *"@$ROOT/ansible/vars/demo_aws.yml"*) pass "the AWS demo variables are passed" ;; *) fail "vars file: $pb" ;; esac
grep -q 'ssh -N -L 3000:127.0.0.1:3000 ubuntu@198.51.100.20' "$tmp/o.txt" && pass "up prints the ssh tunnel to Grafana" || fail "no tunnel line: $(tail -6 "$tmp/o.txt")"
grep -q "user 'demo'" "$tmp/o.txt" && pass "up names the read-only login" || fail "no viewer login in the output"

out=$(FAKE_DATASET=1 "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && printf '%s\n' "$out" | grep -q 'already recorded'; then pass "a second up does not start a second stand"; else fail "second up: $out"; fi

reset
"$DEMO" up --yes > "$tmp/o.txt" 2>&1
case $(grep '^playbook ' "$LOG") in *demo_dataset_restore=false*) pass "without a saved dataset the data is loaded from scratch" ;; *) fail "no-dataset mode: $(grep '^playbook ' "$LOG")" ;; esac
grep -q "run '.*save' afterwards" "$tmp/o.txt" && pass "and the operator is told to save it" || fail "no save hint"

reset
FAKE_DATASET=1 "$DEMO" up --fresh --yes > /dev/null 2>&1
case $(grep '^playbook ' "$LOG") in *demo_dataset_restore=false*) pass "--fresh loads from scratch even with a saved dataset" ;; *) fail "--fresh" ;; esac

for bad in 0.0.0.0/0 10.0.0.0/4 'x.y/32'; do
  reset
  out=$("$DEMO" up --grafana-cidr "$bad" --yes 2>&1)
  if [ "$?" -ne 0 ] && ! grep -q '^stand ' "$LOG"; then pass "--grafana-cidr $bad is refused before anything starts"; else fail "--grafana-cidr $bad accepted: $out"; fi
done
reset
"$DEMO" up --grafana-cidr 198.51.100.7 --grafana-cidr 203.0.113.0/24 --hours 2 --yes > "$tmp/o.txt" 2>&1
up_line=$(grep '^stand demo htap-demo up' "$LOG")
case $up_line in *'cidrs=["198.51.100.7/32","203.0.113.0/24"]'*) pass "named Grafana addresses reach terraform as a list" ;; *) fail "cidr list: $up_line" ;; esac
case $up_line in *"max=2 "*) pass "--hours sets the lifetime" ;; *) fail "--hours: $up_line" ;; esac
grep -q 'direct (only from 198.51.100.7/32,203.0.113.0/24): http://198.51.100.20:3000/' "$tmp/o.txt" && pass "the direct Grafana address is printed with its allowed sources" || fail "direct url: $(grep -i grafana "$tmp/o.txt")"

reset
out=$("$DEMO" up --hours 13 --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^stand ' "$LOG"; then pass "a lifetime above DEMO_MAX_HOURS is refused"; else fail "--hours 13: $out"; fi

reset
FAKE_PLAYBOOK_RC=2 "$DEMO" up --yes > "$tmp/o.txt" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && grep -q '^stand demo htap-demo grace 90' "$LOG"; then pass "a failed provisioning shortens the stand's life to 90 minutes"; else fail "failure grace (rc=$rc): $(cat "$LOG")"; fi

reset
"$DEMO" up --yes > /dev/null 2>&1
up_at=$(( $(date +%s) - 5400 ))
sed -i.bak "s/^UP_AT=.*/UP_AT=$up_at/" "$SF"
: > "$LOG"
"$DEMO" extend 3 > "$tmp/o.txt" 2>&1
case $(grep '^stand ' "$LOG") in *"ensure 5 max=5"*) pass "extend 3 after 1.5 h moves the deadline to 5 h since up" ;; *) fail "extend: $(cat "$LOG")" ;; esac
: > "$LOG"
out=$("$DEMO" extend 20 2>&1)
if [ "$?" -ne 0 ] && ! grep -q 'ensure' "$LOG"; then pass "extend beyond DEMO_MAX_HOURS is refused"; else fail "extend 20: $out"; fi
: > "$LOG"
DEMO_MAX_HOURS=30 "$DEMO" extend 20 > /dev/null 2>&1
grep -q 'ensure 22' "$LOG" && pass "a deliberate DEMO_MAX_HOURS allows a longer stand" || fail "extend with DEMO_MAX_HOURS: $(cat "$LOG")"

: > "$LOG"
"$DEMO" save --yes > "$tmp/o.txt" 2>&1
case $(grep '^playbook ' "$LOG") in *playbooks/demo_dataset.yml*demo_dataset_bucket=htap-demo-data-123456789012*) pass "save runs the dataset playbook against our bucket" ;; *) fail "save: $(cat "$LOG")" ;; esac

: > "$LOG"
out=$("$DEMO" data-destroy --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -q 's3 rm' "$LOG"; then pass "data-destroy refuses while a demo stand is recorded"; else fail "data-destroy with a stand: $out"; fi

: > "$LOG"
"$DEMO" down --yes > "$tmp/o.txt" 2>&1
if grep -q '^stand demo htap-demo down --yes' "$LOG"; then pass "down destroys the demo stand through stand.sh"; else fail "down: $(cat "$LOG")"; fi
if grep -Eq 'terraform demo-data .*(destroy|apply)|s3 rm|delete' "$LOG"; then fail "down touched the saved dataset: $(cat "$LOG")"; else pass "down leaves the saved dataset and its store alone"; fi
grep -q 'saved dataset stays' "$tmp/o.txt" && pass "down says where the dataset stays" || fail "down output: $(cat "$tmp/o.txt")"

: > "$LOG"
FAKE_DATASET=1 "$DEMO" data-status > "$tmp/o.txt" 2>&1
grep -q 'about 0.40 USD per month' "$tmp/o.txt" && pass "data-status states the monthly cost of the stored dataset" || fail "data-status: $(cat "$tmp/o.txt")"
grep -q 'replica     4.00 GiB' "$tmp/o.txt" && pass "data-status lists the parts from the manifest" || fail "data-status parts: $(cat "$tmp/o.txt")"

: > "$LOG"
out=$(FAKE_BUCKET=twin-y-bucket "$DEMO" data-status 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^aws ' "$LOG"; then pass "a bucket outside htap-demo-data-<account> is never queried"; else fail "foreign bucket: $out"; fi

: > "$LOG"
out=$("$DEMO" data-destroy 2>&1)
if [ "$?" -ne 0 ] && ! grep -q 's3 rm' "$LOG"; then pass "data-destroy needs --yes"; else fail "data-destroy without --yes: $out"; fi
"$DEMO" data-destroy --yes > "$tmp/o.txt" 2>&1
if grep -q '^aws --region us-east-1 s3 rm s3://htap-demo-data-123456789012/ --recursive' "$LOG" && grep -q '^terraform demo-data ws=htap-demo-data destroy' "$LOG"; then pass "data-destroy empties exactly our bucket and destroys envs/demo-data"; else fail "data-destroy: $(cat "$LOG")"; fi

types=$("$AWS_DIR/stand.sh" demo htap-demo types 2>&1)
if [ "$(printf '%s\n' "$types" | grep -c '^\(src\|rep\|cli\) ')" -eq 3 ] && [ "$(printf '%s\n' "$types" | grep -c .)" -eq 3 ]; then pass "stand.sh plans exactly the three demo nodes"; else fail "stand.sh demo types: $types"; fi
if "$AWS_DIR/stand.sh" demo htap-cdc4 status > /dev/null 2>&1; then fail "stand.sh accepted a benchmark workspace for the demo shape"; else pass "the demo shape cannot run in a benchmark workspace"; fi
pf=$("$AWS_DIR/preflight.sh" --shape demo 2>&1)
if printf '%s\n' "$pf" | grep -q '== engine and CDC pair (arm64)'; then pass "preflight knows the demo shape (arm64 pair)"; else fail "preflight --shape demo"; fi

python3 - "$ROOT" <<'PY' && pass "the dataset and load plays of demo.yml are off unless asked for" || fail "demo.yml defaults"
import sys, yaml
root = sys.argv[1]
gv = yaml.safe_load(open(root + "/ansible/group_vars/all.yml"))
assert gv["demo_dataset_restore"] is False and gv["demo_live_load"] is False
plays = {p.get("name"): p for p in yaml.safe_load(open(root + "/ansible/playbooks/demo.yml")) if isinstance(p, dict)}
restore = plays["Restore the saved demo dataset on the OLTP and analytics servers"]["roles"][0]
assert "demo_dataset_restore | bool" in restore["when"]
for name in ("Demo fixture on the client (sysbench prepare)", "Initial CDC snapshot and stream on the analytics server"):
    assert "not demo_dataset_restore | bool" in plays[name]["roles"][0]["when"], name
assert "demo_live_load | bool" in plays["Live demo load through ProxySQL"]["roles"][0]["when"]
PY

mkdir -p "$tmp/py/boto3/s3"
printf 'def client(*a, **k):\n    raise SystemExit("no AWS call expected")\n' > "$tmp/py/boto3/__init__.py"
: > "$tmp/py/boto3/s3/__init__.py"
printf 'class TransferConfig:\n    def __init__(self, **k):\n        pass\n' > "$tmp/py/boto3/s3/transfer.py"
helper=$ROOT/ansible/roles/demo_dataset/files/cdc-demo-dataset.py
for key in other/x datasets/../x datasetsx/y; do
  if PYTHONPATH=$tmp/py python3 "$helper" --bucket b --region r --prefix datasets get "$key" > /dev/null 2>&1; then fail "the transfer helper accepted key $key"; else pass "the transfer helper refuses key $key outside its prefix"; fi
done

q=$ROOT/ansible/roles/demo_load/files/cdc-demo-queries.sh
pattern=$(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["proxysql_report_pattern"])' "$ROOT/ansible/roles/proxysql/defaults/main.yml")
miss=$(grep -o 'sql="[^"]*"' "$q" | sed 's/^sql="//; s/"$//; s/\$t/3/' | python3 -c '
import re, sys
p = re.compile(sys.argv[1])
bad = [l.strip() for l in sys.stdin if l.strip() and not p.search(l.strip())]
print("; ".join(bad))
' "$pattern")
if [ -z "$miss" ]; then pass "every demo analytics query matches the ProxySQL report rule (goes to the DuckDB replica)"; else fail "queries that ProxySQL would send to the source: $miss"; fi

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: demo stand checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
