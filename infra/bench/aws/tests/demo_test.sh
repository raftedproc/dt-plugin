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
    exit "${FAKE_UP_RC:-0}"
    ;;
  ensure)
    up_at=$(sed -n 's/^UP_AT=//p' "$sf")
    grep -v '^WATCHDOG_DEADLINE=' "$sf" > "$sf.tmp"
    printf 'WATCHDOG_DEADLINE=%s\n' "$(( up_at + $1 * 3600 ))" >> "$sf.tmp"
    mv "$sf.tmp" "$sf"
    ;;
  count) [ "${FAKE_COUNT_RC:-0}" = 0 ] || exit 3; echo "${FAKE_COUNT:-instances=0 volumes=0}"; exit 0 ;;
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
    [ "${args[1]}" = -json ] || exit 1
    if [ -f "$FAKE_DATA/applied" ]; then
      printf '{"bucket":{"value":"%s"},"prefix":{"value":"datasets"},"instance_profile":{"value":"htap-demo-data-node"}}' "${FAKE_BUCKET:-htap-demo-data-123456789012}"
    else
      printf '{}'
    fi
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
  *" head-object "*)
    [ -z "${FAKE_HEAD_ERROR:-}" ] || { echo "An error occurred ($FAKE_HEAD_ERROR) when calling the HeadObject operation: Forbidden" >&2; exit 254; }
    [ "${FAKE_DATASET:-0}" = 1 ] || { echo "An error occurred (404) when calling the HeadObject operation: Not Found" >&2; exit 254; }
    exit 0
    ;;
  *" get-bucket-tagging "*) echo "${FAKE_BUCKET_TAG:-htap-demo-data}" ;;
  *" s3 cp "*)
    [ "${FAKE_DATASET:-0}" = 1 ] || exit 1
    sed "s/13[.]2[.]1+maria/${FAKE_MANIFEST_MARIADB:-13.2.1+maria}/" <<'J'
{"schema": 1, "name": "sb8x10000000", "created_at": "2026-12-16T10:00:00Z", "cluster": "htap-demo", "mariadb_package_version": "1:13.2.1+maria~ubu2404", "duckdb_pair_tag": "2.0.1-3;duckdb-api=10", "arch": "arm64", "tables": ["sbtest1"], "table_size": 10000000, "cdc": {"bootstrap_file": "source-bin.000021", "bootstrap_position": "389"}, "parts": {"source": {"key": "datasets/sb8x10000000/x/source.tar.zst", "bytes": 12884901888}, "replica": {"key": "datasets/sb8x10000000/x/replica.tar.zst", "bytes": "4294967296"}}}
J
    ;;
  *" list-objects-v2 "*) echo 17179869184 ;;
  *" list-multipart-uploads "*) [ -z "${FAKE_MULTIPART_FAIL:-}" ] || exit 255; echo None ;;
  *" list-object-versions "*)
    [ -z "${FAKE_VERSIONS_FAIL:-}" ] || exit 255
    python3 -I -c '
import json, os, sys
path, page, args = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
if "--max-keys" in args:
    page = min(page, int(args[args.index("--max-keys") + 1]))
rows = [line.split() for line in open(path)] if os.path.exists(path) else []
rows = rows[:page]
if rows:
    out = {"Versions": [], "DeleteMarkers": []}
    for kind, key, version in rows:
        out["Versions" if kind == "V" else "DeleteMarkers"].append({"Key": key, "VersionId": version})
    print(json.dumps({k: v for k, v in out.items() if v}))
' "$FAKE_DATA/versions" "${FAKE_PAGE:-100000}" "$@"
    ;;
  *" delete-objects "*)
    python3 -I -c '
import json, os, sys
path, batches, fail, args = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
spec = args[args.index("--delete") + 1]
assert spec.startswith("file://"), spec
objects = json.load(open(spec[len("file://"):]))["Objects"]
open(batches, "a").write("%d\n" % len(objects))
if fail:
    print(json.dumps({"Errors": [{"Key": o["Key"], "VersionId": o["VersionId"], "Code": "AccessDenied"} for o in objects]}))
    sys.exit(0)
gone = {(o["Key"], o["VersionId"]) for o in objects}
rows = [line.split() for line in open(path)] if os.path.exists(path) else []
with open(path, "w") as handle:
    for kind, key, version in rows:
        if (key, version) not in gone:
            handle.write("%s %s %s\n" % (kind, key, version))
' "$FAKE_DATA/versions" "$FAKE_DATA/batches" "${FAKE_DELETE_ERRORS:-}" "$@"
    ;;
esac
exit 0
X

cat > "$tmp/bin/ansible-playbook" <<'X'
#!/usr/bin/env bash
printf 'playbook %s\n' "$*" >> "$FAKE_LOG"
case " $* " in *" --tags resume "*) exit 0 ;; esac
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
export CDC_BENCH_PAIR_DIR=$tmp/pair
unset CDC_BENCH_LOGIN_DONE DEMO_HOURS DEMO_MAX_HOURS CDC_BENCH_MAX_HOURS
SF=$tmp/state/htap-demo/stand.env
reset() { : > "$LOG"; rm -f "$SF" "$tmp/state/htap-demo/demo.env"; }

reset
unset CDC_BENCH_AWS_ACCOUNT
refused=0
for c in "data-init --yes" data-status "up --yes" provision "extend 2" "save --yes" "down --yes" "data-destroy --yes"; do
  # shellcheck disable=SC2086
  out=$("$DEMO" $c 2>&1)
  rc=$?
  if [ "$rc" -ne 0 ] && grep -q 'CDC_BENCH_AWS_ACCOUNT' <<< "$out" && [ ! -s "$LOG" ]; then refused=$((refused + 1)); else fail "'$c' without CDC_BENCH_AWS_ACCOUNT (rc=$rc): $out $(cat "$LOG")"; : > "$LOG"; fi
done
if [ "$refused" -eq 8 ]; then pass "without CDC_BENCH_AWS_ACCOUNT no demo command reaches terraform, aws or the stand"; fi
out=$(CDC_BENCH_AWS_ACCOUNT=1234 "$DEMO" data-status 2>&1)
if [ "$?" -ne 0 ] && [ ! -s "$LOG" ]; then pass "an account id that is not 12 digits is refused"; else fail "malformed account id: $out"; fi
out=$("$DEMO" status 2>&1)
if [ "$?" -eq 0 ] && grep -q '^AWS: not asked' <<< "$out" && ! grep -q '^stand demo htap-demo count' "$LOG"; then pass "status still shows the local state without the account and says AWS was not asked"; else fail "status without the account: $out $(cat "$LOG")"; fi
out=$("$DEMO" help 2>&1)
if [ "$?" -eq 0 ] && grep -q 'CDC_BENCH_AWS_ACCOUNT' <<< "$out"; then pass "help works without the account and names it"; else fail "help without the account: $out"; fi
export CDC_BENCH_AWS_ACCOUNT=123456789012

reset
out=$("$DEMO" up --yes 2>&1)
rc=$?
if [ "$rc" -ne 0 ] && grep -q "data-init" <<< "$out" && ! grep -q '^stand ' "$LOG"; then pass "up refuses to start machines before the dataset store exists"; else fail "up without data-init (rc=$rc): $out"; fi

reset
"$DEMO" data-init --yes > "$tmp/o.txt" 2>&1 || fail "data-init: $(tail -3 "$tmp/o.txt")"
if grep -q '^terraform demo-data ws=htap-demo-data apply' "$LOG" && ! grep -q '^terraform demo ' "$LOG"; then pass "data-init applies only envs/demo-data in workspace htap-demo-data"; else fail "data-init calls: $(cat "$LOG")"; fi

reset
out=$(CDC_BENCH_SECRETS=$tmp/secrets-short.yml "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && grep -q grafana_viewer_password <<< "$out" && ! grep -q '^stand ' "$LOG"; then pass "up refuses to start without the read-only Grafana password"; else fail "missing viewer secret: $out"; fi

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
if [ "$?" -ne 0 ] && grep -q 'already recorded' <<< "$out"; then pass "a second up does not start a second stand"; else fail "second up: $out"; fi

bash -c 'exec -a "stand.sh demo htap-demo watchdog --until 1" sleep 300' &
old_wd=$!
sleep 300 &
other=$!
sleep 1
echo "$old_wd" > "$tmp/state/htap-demo/watchdog.pid"
"$DEMO" down --yes > /dev/null 2>&1
sleep 1
if ! kill -0 "$old_wd" 2>/dev/null && [ ! -f "$tmp/state/htap-demo/watchdog.pid" ]; then pass "down stops the watchdog of the destroyed stand, so it cannot outlive it into the next up"; else fail "the old watchdog survived down"; fi
echo "$other" > "$tmp/state/htap-demo/watchdog.pid"
"$DEMO" down --yes > /dev/null 2>&1
if kill -0 "$other" 2>/dev/null; then pass "a pid file pointing at another process kills nothing"; else fail "down killed a process that is not our watchdog"; fi
kill "$other" "$old_wd" 2>/dev/null
wait "$other" "$old_wd" 2>/dev/null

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
: > "$LOG"
"$DEMO" provision > "$tmp/o.txt" 2>&1
if grep -q '^stand demo htap-demo ensure 4 ' "$LOG" && grep -q 'destroys itself at' "$tmp/o.txt"; then pass "a successful provision after a failed up gives the stand its 4 h lifetime back"; else fail "lifetime after provision: $(cat "$LOG")"; fi
: > "$LOG"
"$DEMO" provision > /dev/null 2>&1
case $(grep '^playbook ' "$LOG") in *demo_dataset_restore=false*demo_prepare_data=false*) pass "provision on a provisioned stand keeps its data" ;; *) fail "second provision: $(grep '^playbook ' "$LOG")" ;; esac

reset
FAKE_UP_RC=1 "$DEMO" up --yes > "$tmp/o.txt" 2>&1
rc=$?
if [ "$rc" -ne 0 ] && grep -q '^stand demo htap-demo grace 90' "$LOG" && ! grep -q '^playbook ' "$LOG"; then pass "a failure while the machines come up also shortens the stand's life to 90 minutes"; else fail "stand up failure (rc=$rc): $(cat "$LOG")"; fi

reset
out=$(FAKE_COUNT="instances=3 volumes=3" "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^stand demo htap-demo up' "$LOG" && grep -q 'does not know' <<< "$out"; then pass "up refuses when AWS already has demo machines this checkout does not know"; else fail "foreign demo machines: $out"; fi
reset
out=$(FAKE_COUNT_RC=1 "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^stand demo htap-demo up' "$LOG"; then pass "up refuses when AWS cannot be asked about existing machines"; else fail "count failure: $out"; fi

reset
out=$(FAKE_DATASET=1 FAKE_HEAD_ERROR=403 "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^stand demo htap-demo up' "$LOG" && grep -q 'cannot check' <<< "$out"; then pass "an S3 error other than 404 stops up instead of loading the data from scratch"; else fail "head-object 403: $out"; fi
reset
out=$(FAKE_DATASET=1 FAKE_MANIFEST_MARIADB=13.3.0+maria "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^stand demo htap-demo up' "$LOG" && grep -q 'mariadb_package_version' <<< "$out"; then pass "a saved dataset from another MariaDB version is refused before any machine starts"; else fail "manifest mismatch: $out"; fi
reset
mkdir -p "$tmp/pair" && printf '%064d  ha_duckdb.so\n' 7 > "$tmp/pair/SHA256SUMS"
out=$(FAKE_DATASET=1 "$DEMO" up --yes 2>&1)
rc=$?
rm -rf "$tmp/pair"
if [ "$rc" -ne 0 ] && ! grep -q '^stand demo htap-demo up' "$LOG" && grep -q 'engine_sha256' <<< "$out"; then pass "a saved dataset built with another engine binary is refused before any machine starts"; else fail "engine sha mismatch: $out"; fi

reset
"$DEMO" up --hours 08 --yes > /dev/null 2>&1
case $(grep '^stand demo htap-demo up' "$LOG") in *"max=8 "*) pass "--hours 08 is read as 8 hours" ;; *) fail "--hours 08: $(cat "$LOG")" ;; esac
reset
out=$("$DEMO" up --hours 2>&1)
if [ "$?" -ne 0 ] && grep -q -- '--hours needs' <<< "$out"; then pass "--hours without a value is refused with a message"; else fail "--hours without value: $out"; fi
reset
sed '/^cdc_password/d' "$tmp/secrets.yml" > "$tmp/secrets-nocdc.yml"
out=$(CDC_BENCH_SECRETS=$tmp/secrets-nocdc.yml "$DEMO" up --yes 2>&1)
if [ "$?" -ne 0 ] && grep -q cdc_password <<< "$out" && ! grep -q '^stand ' "$LOG"; then pass "up refuses to start without the database passwords"; else fail "missing cdc_password: $out"; fi

reset
FAKE_DATASET=1 "$DEMO" up --yes > /dev/null 2>&1
: > "$LOG"
out=$("$DEMO" provision --fresh 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^playbook ' "$LOG"; then pass "provision --fresh is refused on a stand with a restored dataset"; else fail "provision --fresh on restored: $out"; fi
"$DEMO" status > "$tmp/o.txt" 2>&1
grep -q '^AWS: instances=0 volumes=0' "$tmp/o.txt" && grep -q '^WATCHDOG=NOT RUNNING' "$tmp/o.txt" && pass "status asks AWS and says whether the watchdog runs" || fail "status: $(cat "$tmp/o.txt")"

set_age() {
  local up_at=$(( $(date +%s) - $1 * 60 ))
  printf 'SHAPE=demo\nWORKSPACE=htap-demo\nUP_AT=%s\nWATCHDOG_DEADLINE=%s\n' "$up_at" "$(( up_at + $2 * 60 ))" > "$SF"
}
deadline_h() { echo $(( ($(sed -n 's/^WATCHDOG_DEADLINE=//p' "$SF") - $(sed -n 's/^UP_AT=//p' "$SF")) / 3600 )); }

reset
"$DEMO" up --yes > /dev/null 2>&1
set_age 59 240
: > "$LOG"
"$DEMO" extend 1 > "$tmp/o.txt" 2>&1
if grep -q 'ensure 4 ' "$LOG" && [ "$(deadline_h)" -eq 4 ]; then pass "extend 1 one hour into a 4 h stand never shortens its life"; else fail "extend 1: $(cat "$LOG") deadline $(deadline_h) h"; fi
: > "$LOG"
"$DEMO" extend 8 > "$tmp/o.txt" 2>&1
if grep -q 'ensure 9 ' "$LOG" && [ "$(deadline_h)" -eq 9 ]; then pass "extend 8 one hour after up keeps the stand 8 h from now (9 h since up)"; else fail "extend 8: $(cat "$LOG") deadline $(deadline_h) h"; fi
grep -q '^HOURS=9$' "$tmp/state/htap-demo/demo.env" && pass "extend records the new lifetime for later provisioning" || fail "HOURS after extend: $(cat "$tmp/state/htap-demo/demo.env")"
: > "$LOG"
out=$("$DEMO" extend 0 2>&1)
if [ "$?" -ne 0 ] && ! grep -q 'ensure' "$LOG"; then pass "extend 0 is refused"; else fail "extend 0: $out"; fi
: > "$LOG"
"$DEMO" extend 08 > "$tmp/o.txt" 2>&1
grep -q 'ensure 9 ' "$LOG" && pass "extend 08 is read as 8 hours, not as an octal number" || fail "extend 08: $(cat "$tmp/o.txt")"
: > "$LOG"
out=$("$DEMO" extend 20 2>&1)
if [ "$?" -ne 0 ] && ! grep -q 'ensure' "$LOG"; then pass "extend beyond DEMO_MAX_HOURS is refused"; else fail "extend 20: $out"; fi
: > "$LOG"
DEMO_MAX_HOURS=30 "$DEMO" extend 20 > /dev/null 2>&1
grep -q 'ensure 21 ' "$LOG" && pass "a deliberate DEMO_MAX_HOURS allows a longer stand" || fail "extend with DEMO_MAX_HOURS: $(cat "$LOG")"

set_age 59 60
: > "$LOG"
out=$("$DEMO" save --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^playbook ' "$LOG" && grep -q 'extend' <<< "$out"; then pass "save is refused with less than an hour of lifetime left"; else fail "save near the deadline: $out"; fi
set_age 59 600
: > "$LOG"
out=$(FAKE_PLAYBOOK_RC=2 "$DEMO" save --yes 2>&1)
if [ "$?" -ne 0 ] && grep -q '^playbook .*demo_dataset.yml.*--tags resume' "$LOG"; then pass "a failed save restarts the live load and reports the failure"; else fail "failed save: $(cat "$LOG") $out"; fi
: > "$LOG"
"$DEMO" save --yes > "$tmp/o.txt" 2>&1
case $(grep '^playbook ' "$LOG") in *playbooks/demo_dataset.yml*demo_dataset_bucket=htap-demo-data-123456789012*) pass "save runs the dataset playbook against our bucket" ;; *) fail "save: $(cat "$LOG")" ;; esac

: > "$LOG"
out=$("$DEMO" data-destroy --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -Eq 'list-object-versions|delete-objects' "$LOG"; then pass "data-destroy refuses while a demo stand is recorded"; else fail "data-destroy with a stand: $out"; fi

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
out=$(FAKE_BUCKET=htap-demo-data-999999999999 "$DEMO" data-status 2>&1)
if [ "$?" -ne 0 ] && ! grep -q '^aws ' "$LOG"; then pass "the dataset bucket of another account than CDC_BENCH_AWS_ACCOUNT is never queried"; else fail "bucket of another account: $out"; fi

versions() {
  rm -f "${tmp:?}/data/batches"
  python3 -I -c '
import sys
n_versions, n_markers = int(sys.argv[2]), int(sys.argv[3])
with open(sys.argv[1], "w") as handle:
    for i in range(n_versions):
        handle.write("V datasets/sb8/part-%05d v%d\n" % (i // 2, i))
    for i in range(n_markers):
        handle.write("D datasets/sb8/part-%05d m%d\n" % (i, i))
' "$tmp/data/versions" "$1" "$2"
}
batches() { tr '\n' ' ' < "$tmp/data/batches" 2> /dev/null; }
destroyed() { grep -q '^terraform demo-data ws=htap-demo-data destroy' "$LOG"; }

: > "$LOG"
versions 3 2
out=$("$DEMO" data-destroy 2>&1)
if [ "$?" -ne 0 ] && ! grep -Eq 'list-object-versions|delete-objects' "$LOG"; then pass "data-destroy needs --yes"; else fail "data-destroy without --yes: $out"; fi
: > "$LOG"
out=$(FAKE_BUCKET_TAG=twin-y "$DEMO" data-destroy --yes 2>&1)
if [ "$?" -ne 0 ] && ! grep -Eq 'list-object-versions|delete-objects' "$LOG" && [ "$(grep -c . "$tmp/data/versions")" -eq 5 ]; then pass "data-destroy refuses a bucket whose cluster tag is not htap-demo-data before it lists or deletes anything"; else fail "foreign bucket tag: $out"; fi
: > "$LOG"
out=$(FAKE_MULTIPART_FAIL=1 "$DEMO" data-destroy --yes 2>&1)
if [ "$?" -ne 0 ] && ! destroyed; then pass "data-destroy stops when unfinished uploads cannot be listed"; else fail "multipart failure: $out"; fi
: > "$LOG"
versions 3 2
out=$(FAKE_VERSIONS_FAIL=1 "$DEMO" data-destroy --yes 2>&1)
if [ "$?" -ne 0 ] && ! destroyed && ! grep -q 'delete-objects' "$LOG"; then pass "data-destroy stops when the object versions cannot be listed"; else fail "version listing failure: $out"; fi
: > "$LOG"
out=$(FAKE_DELETE_ERRORS=1 "$DEMO" data-destroy --yes 2>&1)
if [ "$?" -ne 0 ] && ! destroyed && [ "$(batches)" = "5 " ] && grep -q '5 not deleted' <<< "$out"; then pass "data-destroy stops, without looping, when S3 refuses to delete versions"; else fail "refused deletes (batches $(batches)): $out"; fi
: > "$LOG"
versions 1500 1000
"$DEMO" data-destroy --yes > "$tmp/o.txt" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && [ "$(batches)" = "1000 1000 500 " ] && [ ! -s "$tmp/data/versions" ] && destroyed && grep -q '2500 object versions and delete markers removed' "$tmp/o.txt"; then
  pass "data-destroy removes 2500 versions and delete markers in batches of at most 1000 before the bucket is destroyed"
else
  fail "data-destroy with 2500 versions (rc=$rc, batches $(batches)): $(tail -3 "$tmp/o.txt")"
fi
touch "$tmp/data/applied"
: > "$LOG"
versions 0 0
"$DEMO" data-destroy --yes > "$tmp/o.txt" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && ! grep -q 'delete-objects' "$LOG" && destroyed; then pass "data-destroy succeeds on a bucket that holds no versions at all"; else fail "data-destroy on an empty bucket (rc=$rc): $(tail -3 "$tmp/o.txt")"; fi
touch "$tmp/data/applied"
: > "$LOG"
versions 3 2
FAKE_PAGE=2 "$DEMO" data-destroy --yes > "$tmp/o.txt" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && [ "$(batches)" = "2 2 1 " ] && [ ! -s "$tmp/data/versions" ] && ! grep -q ' s3 rm ' "$LOG" \
  && awk '/get-bucket-tagging/ && !tag {tag = NR} /list-object-versions/ && !list {list = NR} /delete-objects/ {del = NR} /terraform demo-data .* destroy/ {tf = NR} END {exit !(tag && tag < list && del && del < tf)}' "$LOG" \
  && ! grep -E 'list-object-versions|delete-objects' "$LOG" | grep -qv -- '--bucket htap-demo-data-123456789012 '; then
  pass "data-destroy checks the cluster tag first, then removes every version and delete marker of exactly our bucket page by page, then destroys envs/demo-data"
else
  fail "data-destroy (rc=$rc, batches $(batches)): $(cat "$LOG")"
fi
out=$("$DEMO" data-status 2>&1)
if [ "$?" -ne 0 ] && grep -q "run '.*data-init' once" <<< "$out" && ! grep -q 'does not belong' <<< "$out"; then pass "after data-destroy the commands ask for data-init"; else fail "after data-destroy: $out"; fi

types=$("$AWS_DIR/stand.sh" demo htap-demo types 2>&1)
if [ "$(printf '%s\n' "$types" | grep -c '^\(src\|rep\|cli\) ')" -eq 3 ] && [ "$(printf '%s\n' "$types" | grep -c .)" -eq 3 ]; then pass "stand.sh plans exactly the three demo nodes"; else fail "stand.sh demo types: $types"; fi
if "$AWS_DIR/stand.sh" demo htap-cdc4 status > /dev/null 2>&1; then fail "stand.sh accepted a benchmark workspace for the demo shape"; else pass "the demo shape cannot run in a benchmark workspace"; fi
pf=$("$AWS_DIR/preflight.sh" --shape demo 2>&1)
if grep -q '== engine and CDC pair (arm64)' <<< "$pf"; then pass "preflight knows the demo shape (arm64 pair)"; else fail "preflight --shape demo"; fi

python3 - "$ROOT" <<'PY' && pass "the dataset and load plays of demo.yml are off unless asked for; the source creates its CA before the replica copies it; the CDC checkpoint is read as text (its columns are binary)" || fail "demo.yml defaults"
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
assert plays["Restore the saved demo dataset on the OLTP and analytics servers"].get("any_errors_fatal") is True
names = list(plays)
assert names.index("Prove that CDC resumed on the restored replica") > names.index("Live demo load through ProxySQL")
assert names.index("Common packages on the OLTP host") < names.index("Common packages on the analytics and client hosts")
save = {p.get("name"): p for p in yaml.safe_load(open(root + "/ansible/playbooks/demo_dataset.yml")) if isinstance(p, dict)}
assert save["Save the demo dataset"].get("any_errors_fatal") is True
assert save["Resume the live demo load"].get("tags") == ["resume"]
for f in ("save.yml", "restore.yml"):
    t = open(root + "/ansible/roles/demo_dataset/tasks/" + f).read()
    assert "CAST(`identity` AS CHAR)" in t and "CAST(`file` AS CHAR)" in t and "SELECT `identity`" not in t, f
PY

mkdir -p "$tmp/py/boto3/s3"
printf 'def client(*a, **k):\n    raise SystemExit("no AWS call expected")\n' > "$tmp/py/boto3/__init__.py"
: > "$tmp/py/boto3/s3/__init__.py"
printf 'class TransferConfig:\n    def __init__(self, **k):\n        pass\n' > "$tmp/py/boto3/s3/transfer.py"
helper=$ROOT/ansible/roles/demo_dataset/files/cdc-demo-dataset.py
for key in other/x datasets/../x datasetsx/y; do
  if PYTHONPATH=$tmp/py python3 "$helper" --bucket b --region r --prefix datasets get "$key" > /dev/null 2>&1; then fail "the transfer helper accepted key $key"; else pass "the transfer helper refuses key $key outside its prefix"; fi
done

python3 - "$ROOT/ansible/roles/demo_dataset/files/cdc-demo-drained.py" <<'PYEOF' && pass "the drain check waits for every source transaction and ignores rotate and checkpoint events" || fail "drain check logic"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("drained", sys.argv[1])
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
def status(rf, rp, ap=None, state="RUNNING", pending="0"):
    return {"Duckdb_cdc_state": state, "Duckdb_cdc_pending_records": pending, "Duckdb_cdc_buffered_records": "0",
            "Duckdb_cdc_received_file": rf, "Duckdb_cdc_received_position": str(rp),
            "Duckdb_cdc_applied_file": rf, "Duckdb_cdc_applied_position": str(ap if ap is not None else rp)}
logs = {("b.1", 900): ["Rotate"], ("b.2", 4): ["Format_desc", "Gtid_list", "Binlog_checkpoint"]}
events = lambda name, pos, limit: logs.get((name, pos), [])
assert d.judge(status("b.1", 900), ["b.1", "b.2"], events, 2000)[0] == d.DRAINED
assert d.judge(status("b.2", 4), ["b.1", "b.2"], events, 2000)[0] == d.DRAINED
logs[("b.2", 4)] = ["Format_desc", "Gtid_list", "Gtid", "Query", "Xid"]
assert d.judge(status("b.1", 900), ["b.1", "b.2"], events, 2000)[0] == d.WAITING
assert d.judge(status("b.1", 900, ap=800), ["b.1", "b.2"], events, 2000)[0] == d.WAITING
assert d.judge(status("b.1", 900, pending="3"), ["b.1", "b.2"], events, 2000)[0] == d.WAITING
assert d.judge(status("b.1", 900, state="CONNECTING"), ["b.1", "b.2"], events, 2000)[0] == d.WAITING
assert d.judge(status("b.0", 900), ["b.1", "b.2"], events, 2000)[0] == d.BROKEN
assert d.judge(status("b.1", 900), ["b.1"], lambda n, p, l: ["Write_rows_v1"] * l, 5)[0] == d.WAITING
PYEOF

mkdir -p "$tmp/py2/boto3/s3"
cat > "$tmp/py2/boto3/__init__.py" <<'PYEOF'
import os
class _Pages:
    def paginate(self, Bucket, Prefix):
        keys = [Prefix + k for k in ("s1/source.tar.zst", "s2/source.tar.zst", "s3/source.tar.zst", "s3/manifest.json", "current.json")]
        return [{"Contents": [{"Key": k, "Size": 1} for k in keys]}]
class _Client:
    def get_paginator(self, name):
        return _Pages()
    def list_objects_v2(self, Bucket, Prefix, MaxKeys):
        keys = [k for k in os.environ.get("FAKE_KEYS", "").split(",") if k.startswith(Prefix)]
        return {"Contents": [{"Key": k} for k in keys[:MaxKeys]]} if keys else {}
    def delete_objects(self, Bucket, Delete):
        with open(os.environ["FAKE_DELETED"], "a") as f:
            for o in Delete["Objects"]:
                f.write(o["Key"] + "\n")
        if os.environ.get("FAKE_DELETE_ERROR"):
            return {"Errors": [{"Key": Delete["Objects"][0]["Key"], "Code": "AccessDenied", "Message": "denied"}]}
        return {}
def client(*a, **k):
    return _Client()
PYEOF
cp "$tmp/py/boto3/s3/__init__.py" "$tmp/py/boto3/s3/transfer.py" "$tmp/py2/boto3/s3/"
: > "$tmp/deleted"
pruned=$(FAKE_DELETED=$tmp/deleted PYTHONPATH=$tmp/py2 python3 "$helper" --bucket b --region r --prefix datasets prune datasets/sb8 s3 s2)
if [ "$pruned" = 1 ] && [ "$(cat "$tmp/deleted")" = datasets/sb8/s1/source.tar.zst ]; then pass "prune keeps the new dataset and the previous one as a spare"; else fail "prune deleted: $(cat "$tmp/deleted")"; fi
FAKE_KEYS=datasets/sb8/current.json.bak PYTHONPATH=$tmp/py2 python3 "$helper" --bucket b --region r --prefix datasets exists datasets/sb8/current.json && rc=0 || rc=$?
if [ "$rc" = 1 ]; then pass "exists answers 'missing' by listing, so a role without plain ListBucket still tells absent from denied"; else fail "exists on a missing key: rc=$rc"; fi
if FAKE_KEYS=datasets/sb8/current.json PYTHONPATH=$tmp/py2 python3 "$helper" --bucket b --region r --prefix datasets exists datasets/sb8/current.json; then pass "exists finds a stored key"; else fail "exists missed a stored key"; fi
if FAKE_DELETED=$tmp/deleted FAKE_DELETE_ERROR=1 PYTHONPATH=$tmp/py2 python3 "$helper" --bucket b --region r --prefix datasets prune datasets/sb8 s3 > /dev/null 2>&1; then fail "prune hid a failed delete"; else pass "prune reports objects S3 refused to delete"; fi

python3 - "$ROOT" <<'PYEOF' && pass "demo reports reach the DuckDB replica through the report user, the index query stays on the primary, binlogs stay below the disk, Grafana sets the session zone as an offset (no time zone tables needed) and restarts for changed provisioning before its checks, even when a later task fails, and sets the viewer password only when it differs" || fail "demo routing and binlog settings"
import re, sys, yaml
root = sys.argv[1]
d = yaml.safe_load(open(root + "/ansible/vars/demo_aws.yml"))
d.update(yaml.safe_load(open(root + "/ansible/vars/demo_proxysql.yml")))
assert any(u["username"] == d["demo_report_user"] and int(u["default_hostgroup"]) == 30 for u in d["proxysql_extra_users"])
assert re.search(d["proxysql_report_pattern"], "SELECT id,k FROM sbtest1 ORDER BY k LIMIT 20") is None
assert d["mariadb_source_binlog_space_limit"] == "100G"
g = yaml.safe_load(open(root + "/ansible/roles/grafana/defaults/main.yml"))
assert g["grafana_home_dashboard_uid"] != g["grafana_dashboard_uid"]
assert "grafana_home_dashboard_uid" in open(root + "/ansible/roles/grafana/tasks/viewer.yml").read()
vt = {t["name"]: t for t in yaml.safe_load(open(root + "/ansible/roles/grafana/tasks/viewer.yml"))}
assert "grafana_viewer_login.status == 401" in vt["Set the viewer password"]["when"]
assert re.search(r'(?m)^\s+timezone: "\+00:00"$', open(root + "/ansible/roles/grafana/templates/datasource.yml.j2").read())
gt = [t for t in yaml.safe_load(open(root + "/ansible/roles/grafana/tasks/main.yml"))]
order = [t.get("ansible.builtin.meta") or t.get("ansible.builtin.import_tasks") for t in gt]
assert order.index("flush_handlers") < order.index("verify.yml")
dp = {p.get("name"): p for p in yaml.safe_load(open(root + "/ansible/playbooks/demo.yml")) if isinstance(p, dict)}
assert dp["Grafana and the client sampler"].get("force_handlers") is True and dp["Demo metrics store and analytics sampler"].get("force_handlers") is True
PYEOF

printf '\n'
if [ "$FAILED" -eq 0 ]; then echo "== OK: demo stand checks passed =="; else echo "== FAILED: $FAILED =="; exit 1; fi
