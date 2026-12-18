#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SELF=$HERE/demo.sh
ROOT=$(cd "$HERE/../.." && pwd)
PLAYBOOK_DIR=$ROOT/ansible
SECRETS=${CDC_BENCH_SECRETS:-$PLAYBOOK_DIR/secrets.yml}
DEMO_VARS=$PLAYBOOK_DIR/vars/demo_aws.yml
SHAPE=demo
WS=htap-demo
DATA_ENV=demo-data
DATA_WS=htap-demo-data
DEFAULT_HOURS=${DEMO_HOURS:-4}
MAX_HOURS=${DEMO_MAX_HOURS:-12}
FAIL_GRACE_MIN=${DEMO_FAIL_GRACE_MIN:-90}
S3_GB_MONTH_USD=${DEMO_S3_GB_MONTH_USD:-0.023}
GRAFANA_PORT=3000
STAND_CMD=${DEMO_STAND_CMD:-$HERE/stand.sh}
TF=${TF:-terraform}

export AWS_RETRY_MODE=adaptive AWS_MAX_ATTEMPTS=8 AWS_PAGER=

usage() {
  cat <<'USAGE'
Usage: bench/aws/demo.sh COMMAND [options]

The demo stand is the terraform shape 'demo' (cluster htap-demo). Its saved dataset lives in
terraform/envs/demo-data (cluster htap-demo-data): an S3 bucket and the node role, kept between demos.

Commands
  data-init [--yes]          create or update the dataset bucket and the node role (no running cost)
  data-status                the saved dataset: date, versions, size and monthly cost
  up [--fresh] [--hours H] [--grafana-cidr CIDR]... [--yes]
                             bring the stand up, restore the saved dataset (or load it from scratch with --fresh
                             or when none is saved), start the live load and print the Grafana address;
                             the stand destroys itself after H hours (default 4)
  provision [--fresh | --restore | --skip-data] [ansible args]
                             run the demo playbook again on the running stand; once the data is in place
                             it is kept unless --restore or --fresh is given, and the lifetime is renewed
  url                        Grafana address, viewer login and the ssh tunnel command
  tunnel                     open the ssh tunnel to Grafana on localhost:3000 (stays in the foreground)
  status                     stand state, time left, dataset mode, Grafana address
  extend HOURS               keep the stand at least HOURS from now; never shortens it, never beyond DEMO_MAX_HOURS since up (default 12)
  save [--yes]               store the running stand's data as the saved dataset (the demo pauses for a few minutes)
  down [--yes]               destroy the stand and verify; the saved dataset stays
  data-destroy --yes         delete the saved dataset, the bucket and the node role

CDC_BENCH_AWS_ACCOUNT (the 12-digit account id) is required by every command except url, tunnel, status and help:
terraform is pinned to that account and the dataset bucket must be the one of that account.
USAGE
}

[ $# -ge 1 ] || { usage >&2; exit 2; }
. "$HERE/login_env.sh"
relogin "$SELF" "$@"
CMD=$1
shift

die() { printf 'demo.sh: %s\n' "$*" >&2; exit 1; }
epoch() { date +%s; }

ENVDIR=$ROOT/terraform/envs/$SHAPE
DATA_DIR=$ROOT/terraform/envs/$DATA_ENV
tfvar_of() { sed -n "s/^$2 *= *\"\\(.*\\)\"/\\1/p" "$1" | head -1; }
CLUSTER=$(tfvar_of "$ENVDIR/terraform.tfvars" cluster)
REGION=$(tfvar_of "$ENVDIR/terraform.tfvars" region)
ARCH=$(tfvar_of "$ENVDIR/terraform.tfvars" arch)
PAIR_DIR=${CDC_BENCH_PAIR_DIR:-$ROOT/local/artifacts/pair/$ARCH}
DATA_CLUSTER=$(tfvar_of "$DATA_DIR/terraform.tfvars" cluster)
DATA_REGION=$(tfvar_of "$DATA_DIR/terraform.tfvars" region)
for name in "$CLUSTER" "$DATA_CLUSTER"; do
  case $name in '' | *[!a-z0-9-]* | twin-y*) die "cluster name '$name' is empty, not a plain lower-case name or belongs to another project" ;; esac
done
[ "$CLUSTER" = "$WS" ] || die "terraform/envs/$SHAPE names cluster '$CLUSTER', expected $WS"
[ "$DATA_CLUSTER" = "$DATA_WS" ] || die "terraform/envs/$DATA_ENV names cluster '$DATA_CLUSTER', expected $DATA_WS"
[ "$REGION" = "$DATA_REGION" ] || die "the stand ($REGION) and the dataset ($DATA_REGION) must be in one region"
export AWS_DEFAULT_REGION=$REGION AWS_REGION=$REGION

STATE_DIR=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WS
STATE_FILE=$STATE_DIR/stand.env
DEMO_ENV=$STATE_DIR/demo.env
INVENTORY=${CDC_BENCH_INVENTORY_DIR:-$PLAYBOOK_DIR/inventories/aws}/$WS.yml
KNOWN_HOSTS=$STATE_DIR/known_hosts
mkdir -p "$STATE_DIR"

stand() { "$STAND_CMD" "$SHAPE" "$WS" "$@"; }

kv_get() { [ -f "$1" ] && sed -n "s/^$2=//p" "$1" | head -1 || true; }
demo_get() { kv_get "$DEMO_ENV" "$1"; }
demo_set() {
  local tmp="$DEMO_ENV.tmp.$$"
  { [ -f "$DEMO_ENV" ] && grep -v "^$1=" "$DEMO_ENV"; printf '%s=%s\n' "$1" "$2"; } > "$tmp" || true
  mv "$tmp" "$DEMO_ENV"
}

demo_var() { sed -n "s/^$1: *\\([^ ]*\\) *$/\\1/p" "$DEMO_VARS" | head -1; }
DATASET_NAME="sb$(demo_var demo_bench_tables)x$(demo_var demo_bench_table_size)"

aws_cli() { aws --region "$REGION" "$@"; }

need_account() {
  case ${CDC_BENCH_AWS_ACCOUNT:-} in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) die "set CDC_BENCH_AWS_ACCOUNT to the 12-digit AWS account id the demo may use (got '${CDC_BENCH_AWS_ACCOUNT:-}'): '$CMD' calls AWS and never runs without the account pin" ;;
  esac
}

data_make() {
  need_account
  export TF_VAR_allowed_account_ids="[\"$CDC_BENCH_AWS_ACCOUNT\"]"
  make -s -C "$ROOT/terraform" ENV="$DATA_ENV" TF_WORKSPACE="$DATA_WS" TF="$TF" "$@"
}

data_ready() { data_make init > /dev/null 2>&1; }

purge_bucket() {
  local work n total=0 bad
  work=$(mktemp -d)
  while :; do
    if ! aws_cli s3api list-object-versions --bucket "$BUCKET" --max-keys 1000 --no-paginate --output json > "$work/list.json"; then
      rm -rf "${work:?}"
      die "cannot list the object versions of s3://$BUCKET: the bucket is kept, run data-destroy again"
    fi
    n=$(python3 -I -c '
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read().strip()
data = json.loads(raw) if raw else {}
objects = [{"Key": o["Key"], "VersionId": o["VersionId"]} for kind in ("Versions", "DeleteMarkers") for o in (data.get(kind) or [])][:1000]
json.dump({"Objects": objects, "Quiet": True}, open(sys.argv[2], "w", encoding="utf-8"))
print(len(objects))
' "$work/list.json" "$work/batch.json") || { rm -rf "${work:?}"; die "cannot read the version list of s3://$BUCKET: the bucket is kept"; }
    [ "$n" -gt 0 ] || break
    if ! aws_cli s3api delete-objects --bucket "$BUCKET" --delete "file://$work/batch.json" --output json > "$work/result.json"; then
      rm -rf "${work:?}"
      die "deleting $n object versions of s3://$BUCKET failed: the bucket is kept, run data-destroy again"
    fi
    bad=$(python3 -I -c '
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read().strip()
errors = (json.loads(raw) if raw else {}).get("Errors") or []
if errors:
    first = errors[0]
    print("%d not deleted, first: %s (%s)" % (len(errors), first.get("Key"), first.get("Code")))
' "$work/result.json") || bad="the answer of delete-objects is not readable"
    if [ -n "$bad" ]; then
      rm -rf "${work:?}"
      die "s3://$BUCKET: $bad: the bucket is kept, run data-destroy again"
    fi
    total=$((total + n))
  done
  rm -rf "${work:?}"
  echo "s3://$BUCKET: $total object versions and delete markers removed"
}

data_out() {
  local json
  json=$(cd "$DATA_DIR" && TF_WORKSPACE=$DATA_WS "$TF" output -json 2>/dev/null) || return 1
  printf '%s' "$json" | python3 -I -c 'import json, sys; v = json.load(sys.stdin).get(sys.argv[1], {}).get("value"); sys.exit(1) if not isinstance(v, str) or not v else print(v)' "$1"
}

require_data() {
  data_ready || die "the dataset store does not exist yet: run '$SELF data-init' once (bucket and node role, no running cost)"
  BUCKET=$(data_out bucket) || BUCKET=
  PREFIX=$(data_out prefix) || PREFIX=
  PROFILE=$(data_out instance_profile) || PROFILE=
  [ -n "$BUCKET" ] && [ -n "$PREFIX" ] && [ -n "$PROFILE" ] || die "the dataset store does not exist yet: run '$SELF data-init' once (bucket and node role, no running cost)"
  case $BUCKET in "$DATA_WS"-[0-9]*) ;; *) die "bucket '$BUCKET' does not belong to $DATA_WS" ;; esac
  [ "$BUCKET" = "$DATA_WS-$CDC_BENCH_AWS_ACCOUNT" ] || die "bucket '$BUCKET' is not the dataset bucket of account CDC_BENCH_AWS_ACCOUNT=$CDC_BENCH_AWS_ACCOUNT ($DATA_WS-$CDC_BENCH_AWS_ACCOUNT): nothing was read or changed"
  case $PREFIX in '' | */* | *[!a-z0-9-]*) die "unexpected dataset prefix '$PREFIX'" ;; esac
  CURRENT_KEY=$PREFIX/$DATASET_NAME/current.json
}

dataset_manifest() { aws_cli s3 cp "s3://$BUCKET/$CURRENT_KEY" - 2>/dev/null; }

dataset_exists() {
  local out
  if out=$(aws_cli s3api head-object --bucket "$BUCKET" --key "$CURRENT_KEY" 2>&1 > /dev/null); then return 0; fi
  case $out in *"(404)"* | *"Not Found"* | *NoSuchKey*) return 1 ;; esac
  die "cannot check s3://$BUCKET/$CURRENT_KEY: $out"
}

group_var() { sed -n "s/^$1: *\"\{0,1\}\([^\"]*\)\"\{0,1\} *$/\\1/p" "$PLAYBOOK_DIR/group_vars/all.yml" | head -1; }

pair_sha() { sed -n "s/^\([0-9a-f]\{64\}\)[ ]*[*]\{0,1\}$1[ ]*$/\\1/p" "$PAIR_DIR/SHA256SUMS" 2>/dev/null | head -1; }

dataset_mismatch() {
  local manifest
  manifest=$(dataset_manifest) || { echo "the manifest s3://$BUCKET/$CURRENT_KEY cannot be read"; return 0; }
  printf '%s\n' "$manifest" | python3 -I -c '
import json, sys
m = json.load(sys.stdin)
want = dict(zip(["name", "mariadb_package_version", "duckdb_pair_tag", "arch", "engine_sha256", "cdc_sha256"], sys.argv[1:]))
bad = ["%s: saved %s, this stand %s" % (k, m.get(k, "?"), v) for k, v in want.items() if v and str(m.get(k, "")) != v]
print("; ".join(bad))
' "$DATASET_NAME" "$(group_var mariadb_package_version)" "$(group_var duckdb_pair_version);duckdb-api=$(group_var duckdb_pair_api)" \
    "$ARCH" "$(pair_sha ha_duckdb[.]so)" "$(pair_sha duckdb_cdc[.]so)"
}

secret_ok() {
  local v
  v=$(sed -n "s/^$1: *//p" "$SECRETS" | head -1 | tr -d "\"'")
  [ "${#v}" -ge "$2" ] && case $v in *REPLACE_ME*) false ;; *) true ;; esac
}

require_secrets() {
  [ -f "$SECRETS" ] || die "no secrets file $SECRETS (copy ansible/secrets.example.yml, fill it in, chmod 600)"
  local missing=
  for s in bench_password cdc_password monitor_password proxy_admin_password; do secret_ok "$s" 12 || missing="$missing $s"; done
  secret_ok demo_password 12 || missing="$missing demo_password"
  secret_ok grafana_admin_password 10 || missing="$missing grafana_admin_password"
  secret_ok grafana_viewer_password 10 || missing="$missing grafana_viewer_password"
  [ -z "$missing" ] || die "$SECRETS lacks the secrets:$missing (see ansible/secrets.example.yml)"
}

ensure_local_tfvars() {
  local own=$ENVDIR/local.auto.tfvars base=${DEMO_TFVARS_SOURCE:-$ROOT/terraform/envs/arm-article/local.auto.tfvars}
  if [ ! -f "$own" ] && [ -f "$base" ]; then
    python3 -I -c '
import re, sys
text = open(sys.argv[1]).read()
keep = []
for name in ("ssh_cidrs", "key_name"):
    m = re.search(r"(?ms)^%s\s*=\s*(\[.*?\]|\"[^\"\n]*\")" % name, text)
    if m:
        keep.append("%s = %s" % (name, m.group(1)))
open(sys.argv[2], "w").write("\n".join(keep) + "\n")
' "$base" "$own"
    echo "copied ssh_cidrs and key_name from $base to $own (git-ignored)"
  fi
}

export_ssh_env() {
  if [ -z "${BENCH_SSH_KEY:-}" ] && [ -n "${ANSIBLE_PRIVATE_KEY_FILE:-}" ]; then export BENCH_SSH_KEY=$ANSIBLE_PRIVATE_KEY_FILE; fi
  if [ -n "${BENCH_SSH_KEY:-}" ]; then export ANSIBLE_PRIVATE_KEY_FILE=$BENCH_SSH_KEY; fi
  export ANSIBLE_HOST_KEY_CHECKING=False
}

client_host() {
  [ -f "$INVENTORY" ] || return 1
  ( cd "$PLAYBOOK_DIR" && ansible-inventory -i "$INVENTORY" --list ) | python3 -I -c '
import json, sys
data = json.load(sys.stdin)
hosts = data.get("client", {}).get("hosts", [])
if not hosts:
    sys.exit(1)
v = data["_meta"]["hostvars"][hosts[0]]
print("%s %s" % (v.get("ansible_user", "ubuntu"), v["ansible_host"]))
'
}

print_url() {
  local user ip key_opt=
  read -r user ip < <(client_host) || { echo "no client node in $INVENTORY: is the stand up?" >&2; return 1; }
  if [ -n "${BENCH_SSH_KEY:-}" ]; then key_opt="-i $BENCH_SSH_KEY "; fi
  echo "Grafana, read-only login: user 'demo', password grafana_viewer_password from $SECRETS"
  if [ -n "$(demo_get GRAFANA_CIDRS)" ]; then
    echo "  direct (only from $(demo_get GRAFANA_CIDRS)): http://$ip:$GRAFANA_PORT/"
  else
    echo "  direct access is closed (no --grafana-cidr given)"
  fi
  echo "  through ssh: ssh ${key_opt}-N -L $GRAFANA_PORT:127.0.0.1:$GRAFANA_PORT $user@$ip   then http://localhost:$GRAFANA_PORT/"
  echo "  or: $SELF tunnel"
}

deadline_text() {
  local d
  d=$(kv_get "$STATE_FILE" WATCHDOG_DEADLINE)
  [ -n "$d" ] || { echo "unknown"; return 0; }
  echo "$(date -u -d "@$d" +%FT%TZ 2>/dev/null || date -u -r "$d" +%FT%TZ) ($(( (d - $(epoch)) / 60 )) min left)"
}

whole_hours() {
  case $1 in '' | *[!0-9]*) die "$2 needs a whole number of hours, got '$1'" ;; esac
  echo $(( 10#$1 ))
}

is_watchdog() {
  local line
  case $1 in '' | *[!0-9]*) return 1 ;; esac
  line=$(ps -ww -o command= -p "$1" 2>/dev/null) || return 1
  case $line in *" $SHAPE $WS watchdog"*) return 0 ;; esac
  return 1
}

watchdog_text() {
  local p
  p=$(cat "$STATE_DIR/watchdog.pid" 2>/dev/null) || p=
  if is_watchdog "$p"; then echo "alive (pid $p)"; else echo "NOT RUNNING on this machine: only the node backstop will stop the stand"; fi
}

stop_stale_watchdog() {
  [ -f "$STATE_FILE" ] && return 0
  local p
  p=$(cat "$STATE_DIR/watchdog.pid" 2>/dev/null) || return 0
  if is_watchdog "$p"; then kill "$p" 2>/dev/null || true; fi
  rm -f "$STATE_DIR/watchdog.pid"
}

keep_lifetime() {
  local hours
  hours=$(demo_get HOURS)
  [ -n "$hours" ] || hours=$DEFAULT_HOURS
  CDC_BENCH_MAX_HOURS=$MAX_HOURS stand ensure "$hours" || echo "the $hours h lifetime has run out: the stand is destroyed at the current deadline; '$SELF extend HOURS' keeps it longer" >&2
}

run_demo_playbook() {
  local mode=$1
  shift
  local restore=false
  [ "$mode" = restore ] && restore=true
  export_ssh_env
  ( cd "$PLAYBOOK_DIR" && ansible-playbook -i "$INVENTORY" playbooks/demo.yml \
      -e "@$SECRETS" -e "@$DEMO_VARS" \
      -e "demo_dataset_restore=$restore" -e "demo_dataset_bucket=$BUCKET" -e "demo_dataset_prefix=$PREFIX" \
      -e "demo_dataset_region=$REGION" -e "duckdb_pair_dir=$PAIR_DIR" -e proxysql_placement=client "$@" )
}

case $CMD in
  data-init | data-status | up | provision | extend | save | down | data-destroy) need_account ;;
esac

case $CMD in
  data-init)
    yes=0
    for a in "$@"; do case $a in --yes) yes=1 ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
    data_make NEW_WORKSPACE=1 plan
    if [ "$yes" -ne 1 ]; then
      printf 'Apply this plan? It creates an empty private bucket and an IAM role (no running cost). Type yes: '
      read -r answer
      [ "$answer" = yes ] || { echo "not applied"; exit 1; }
    fi
    data_make NEW_WORKSPACE=1 apply
    require_data
    echo "dataset store ready: s3://$BUCKET/$PREFIX/, node profile $PROFILE"
    ;;

  data-status)
    require_data
    echo "bucket s3://$BUCKET/$PREFIX/ (cluster tag $DATA_WS), dataset $DATASET_NAME"
    if ! manifest=$(dataset_manifest); then
      echo "no saved dataset $DATASET_NAME: 'up' loads the data from scratch, 'save' stores it"
    else
      printf '%s\n' "$manifest" | python3 -I -c '
import json, sys
m = json.load(sys.stdin)
print("saved %s from stand %s, MariaDB %s, pair %s, %s" % (m["created_at"], m.get("cluster", "?"), m["mariadb_package_version"], m["duckdb_pair_tag"], m["arch"]))
print("tables %s x %s rows, CDC bootstrap %s:%s, applied %s:%s" % (len(m["tables"]), m["table_size"], m["cdc"]["bootstrap_file"], m["cdc"]["bootstrap_position"], m["cdc"].get("applied_file", "?"), m["cdc"].get("applied_position", "?")))
for part, p in sorted(m["parts"].items()):
    print("  %-8s %7.2f GiB  %s" % (part, int(p["bytes"]) / 2**30, p["key"]))
'
    fi
    total=$(aws_cli s3api list-objects-v2 --bucket "$BUCKET" --prefix "$PREFIX/" --query 'sum(Contents[].Size)' --output text 2>/dev/null) || total=0
    case $total in '' | None | null) total=0 ;; esac
    python3 -I -c 'import sys; b = float(sys.argv[1]); p = float(sys.argv[2]); print("stored %.2f GB in all, about %.2f USD per month at %.3f USD/GB-month (S3 Standard)" % (b / 1e9, b / 1e9 * p, p))' "$total" "$S3_GB_MONTH_USD"
    ;;

  up)
    fresh=0
    yes=0
    hours=$DEFAULT_HOURS
    cidrs=
    while [ $# -gt 0 ]; do
      case $1 in
        --fresh) fresh=1; shift ;;
        --yes) yes=1; shift ;;
        --hours) [ $# -ge 2 ] || die "--hours needs a number of hours"; hours=$(whole_hours "$2" --hours); shift 2 ;;
        --grafana-cidr) [ $# -ge 2 ] || die "--grafana-cidr needs an address block"; cidrs="$cidrs $2"; shift 2 ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
      esac
    done
    hours=$(whole_hours "$hours" --hours)
    [ "$hours" -ge 1 ] && [ "$hours" -le "$MAX_HOURS" ] || die "--hours must be 1..$MAX_HOURS (DEMO_MAX_HOURS)"
    json=
    for c in $cidrs; do
      case $c in */0 | */[1-7] | *[!0-9./]* | */) die "--grafana-cidr $c: give an IPv4 address block of /8 or narrower, e.g. 203.0.113.10/32" ;; esac
      case $c in */*) ;; *) c="$c/32" ;; esac
      json="$json${json:+,}\"$c\""
    done
    require_secrets
    require_data
    ensure_local_tfvars
    if [ -f "$STATE_FILE" ] && [ "$(kv_get "$DEMO_ENV" PROVISIONED)" = 1 ]; then die "a demo stand is already recorded ($STATE_FILE): '$SELF status', or '$SELF down' first"; fi
    count=$(stand count) || die "cannot ask AWS whether $WS already has machines; nothing was started"
    [ "$count" = "instances=0 volumes=0" ] || [ -f "$STATE_FILE" ] || die "AWS already has machines or disks tagged cluster=$WS ($count) that this checkout does not know: someone else may be running the demo. Check with '$SELF status' on that machine, or '$HERE/stand.sh $SHAPE $WS leftovers'"
    if [ "$fresh" -eq 1 ]; then
      mode=fresh
    elif dataset_exists; then
      mode=restore
      mismatch=$(dataset_mismatch)
      [ -z "$mismatch" ] || die "the saved dataset $DATASET_NAME does not fit this stand ($mismatch): 'up --fresh' and then 'save' to replace it"
    else
      mode=fresh
      echo "no saved dataset $DATASET_NAME in s3://$BUCKET/$PREFIX/: the data is loaded from scratch (about 30 min); run '$SELF save' afterwards"
    fi
    export TF_VAR_grafana_cidrs="[$json]" TF_VAR_iam_instance_profile=$PROFILE CDC_BENCH_MAX_HOURS=$hours
    up_args=()
    if [ "$yes" -eq 1 ]; then up_args+=(--yes); fi
    started=$(epoch)
    demo_set HOURS "$hours"
    stop_stale_watchdog
    if ! stand up ${up_args[@]+"${up_args[@]}"}; then
      if [ -f "$STATE_FILE" ] && [ -f "$INVENTORY" ] && stand grace "$FAIL_GRACE_MIN"; then
        die "bringing the machines up failed: whatever was created is destroyed within $FAIL_GRACE_MIN min. '$SELF status' shows it, '$SELF down' ends it now"
      fi
      die "bringing the machines up failed: whatever was created is destroyed by the watchdog at the $hours h deadline at the latest. '$SELF status' shows it, '$SELF down' ends it now"
    fi
    demo_set MODE "$mode"
    demo_set BUCKET "$BUCKET"
    demo_set GRAFANA_CIDRS "$(printf '%s' "$json" | tr -d '"')"
    demo_set PROVISIONED 0
    nodes_ready=$(epoch)
    if ! run_demo_playbook "$mode"; then
      stand grace "$FAIL_GRACE_MIN" || true
      die "provisioning failed: the stand stays up for at most $FAIL_GRACE_MIN min. Fix and run '$SELF provision', or '$SELF down'"
    fi
    demo_set PROVISIONED 1
    demo_set READY_AT "$(epoch)"
    keep_lifetime
    echo
    echo "demo is live ($mode): nodes in $(( (nodes_ready - started) / 60 )) min, software and data in $(( ($(epoch) - nodes_ready) / 60 )) min"
    export_ssh_env
    print_url
    echo "the stand destroys itself at $(deadline_text); '$SELF extend HOURS' keeps it longer, '$SELF down' ends it now"
    ;;

  provision)
    [ -f "$STATE_FILE" ] || die "no demo stand: '$SELF up' first"
    require_secrets
    require_data
    mode=$(demo_get MODE)
    if [ "$(demo_get PROVISIONED)" = 1 ]; then mode=skip; fi
    args=()
    while [ $# -gt 0 ]; do
      case $1 in
        --fresh) mode=fresh; shift ;;
        --restore) mode=restore; shift ;;
        --skip-data) mode=skip; shift ;;
        *) args+=("$1"); shift ;;
      esac
    done
    if [ "$mode" = fresh ] && [ "$(demo_get MODE)" = restore ]; then
      die "this stand holds a restored dataset: loading the data from scratch would run under a restored CDC replica. '$SELF down' and '$SELF up --fresh' instead"
    fi
    case $mode in
      skip) run_demo_playbook fresh -e demo_prepare_data=false ${args[@]+"${args[@]}"} ;;
      restore | fresh) run_demo_playbook "$mode" ${args[@]+"${args[@]}"} ;;
      *) die "unknown data mode '$mode': pass --fresh, --restore or --skip-data" ;;
    esac
    demo_set PROVISIONED 1
    keep_lifetime
    print_url
    echo "the stand destroys itself at $(deadline_text)"
    ;;

  url)
    export_ssh_env
    print_url
    ;;

  tunnel)
    export_ssh_env
    read -r user ip < <(client_host) || die "no client node in $INVENTORY"
    opts=(-N -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$KNOWN_HOSTS")
    if [ -n "${BENCH_SSH_KEY:-}" ]; then opts+=(-i "$BENCH_SSH_KEY"); fi
    echo "Grafana on http://localhost:$GRAFANA_PORT/ while this command runs (Ctrl-C ends the tunnel, not the stand)"
    exec ssh "${opts[@]}" -L "$GRAFANA_PORT:127.0.0.1:$GRAFANA_PORT" "$user@$ip"
    ;;

  status)
    stand status
    if [ -z "${CDC_BENCH_AWS_ACCOUNT:-}" ]; then echo "AWS: not asked (set CDC_BENCH_AWS_ACCOUNT to compare the local state with AWS)"
    elif count=$(stand count 2>/dev/null); then echo "AWS: $count tagged cluster=$WS"
    else echo "AWS: cannot be asked (credentials, or they belong to another account than CDC_BENCH_AWS_ACCOUNT)"; fi
    if [ -f "$STATE_FILE" ]; then
      echo "WATCHDOG=$(watchdog_text)"
      echo "DATA_MODE=$(demo_get MODE)"
      echo "PROVISIONED=$(demo_get PROVISIONED)"
      echo "DESTROYS_AT=$(deadline_text)"
      export_ssh_env
      print_url || true
    fi
    ;;

  extend)
    [ $# -eq 1 ] || { echo "extend needs HOURS" >&2; exit 2; }
    more=$(whole_hours "$1" extend)
    [ "$more" -ge 1 ] || die "extend needs at least 1 hour"
    [ -f "$STATE_FILE" ] || die "no demo stand"
    up_at=$(kv_get "$STATE_FILE" UP_AT)
    [ -n "$up_at" ] || die "the state file has no UP_AT"
    now=$(epoch)
    current=$(kv_get "$STATE_FILE" WATCHDOG_DEADLINE)
    [ -n "$current" ] || current=$now
    target=$(( now + more * 3600 ))
    if [ "$current" -gt "$target" ]; then target=$current; fi
    total=$(( (target - up_at + 3599) / 3600 ))
    [ "$total" -le "$MAX_HOURS" ] || die "that makes $total h since up, more than DEMO_MAX_HOURS=$MAX_HOURS; raise DEMO_MAX_HOURS on purpose if you really need it"
    demo_set HOURS "$total"
    CDC_BENCH_MAX_HOURS=$MAX_HOURS stand ensure "$total"
    echo "the stand now destroys itself at $(deadline_text)"
    ;;

  save)
    yes=0
    for a in "$@"; do case $a in --yes) yes=1 ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
    [ -f "$STATE_FILE" ] || die "no demo stand: the dataset is saved from a running stand"
    [ "$(demo_get PROVISIONED)" = 1 ] || die "the stand is not provisioned: '$SELF provision' first"
    deadline=$(kv_get "$STATE_FILE" WATCHDOG_DEADLINE)
    if [ -z "$deadline" ] || [ $(( deadline - $(epoch) )) -lt 3600 ]; then die "less than 60 min left before the stand destroys itself ($(deadline_text)): '$SELF extend 2' first, a save takes up to an hour"; fi
    require_data
    if [ "$yes" -ne 1 ]; then
      printf 'Save the data as %s? The live load and both databases stop for several minutes. Type yes: ' "$DATASET_NAME"
      read -r answer
      [ "$answer" = yes ] || { echo "not saved"; exit 1; }
    fi
    export_ssh_env
    save_args=(-i "$INVENTORY" playbooks/demo_dataset.yml -e "@$SECRETS" -e "@$DEMO_VARS" -e "demo_dataset_bucket=$BUCKET"
      -e "demo_dataset_prefix=$PREFIX" -e "demo_dataset_region=$REGION" -e proxysql_placement=client)
    if ! ( cd "$PLAYBOOK_DIR" && ansible-playbook "${save_args[@]}" ); then
      ( cd "$PLAYBOOK_DIR" && ansible-playbook "${save_args[@]}" --tags resume ) || echo "the live load did not restart: '$SELF provision --skip-data --tags load'" >&2
      die "the dataset was not saved; the previous one, if any, is still the current one ('$SELF data-status')"
    fi
    "$SELF" data-status
    ;;

  down)
    args=()
    for a in "$@"; do case $a in --yes) args+=(--yes) ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
    stand down ${args[@]+"${args[@]}"}
    stop_stale_watchdog
    if [ -f "$DEMO_ENV" ]; then mv "$DEMO_ENV" "$DEMO_ENV.destroyed.$(epoch)"; fi
    if data_ready && b=$(data_out bucket) && [ -n "$b" ]; then echo "the saved dataset stays in s3://$b/ ('$SELF data-status')"; fi
    ;;

  data-destroy)
    [ "${1:-}" = --yes ] || die "data-destroy deletes the saved dataset, the bucket and the node role of $DATA_WS: pass --yes"
    [ ! -f "$STATE_FILE" ] || die "a demo stand is recorded ($STATE_FILE): '$SELF down' first"
    require_data
    owner=$(aws_cli s3api get-bucket-tagging --bucket "$BUCKET" --query "TagSet[?Key=='cluster'].Value | [0]" --output text) \
      || die "cannot read the tags of s3://$BUCKET: nothing deleted"
    [ "$owner" = "$DATA_WS" ] || die "s3://$BUCKET carries cluster=$owner, not $DATA_WS: nothing deleted"
    purge_bucket
    uploads=$(aws_cli s3api list-multipart-uploads --bucket "$BUCKET" --query 'Uploads[].[Key,UploadId]' --output text) \
      || die "cannot list unfinished uploads in s3://$BUCKET: the bucket is kept, run data-destroy again"
    printf '%s\n' "$uploads" | while read -r key id; do
      case $key in '' | None) continue ;; esac
      aws_cli s3api abort-multipart-upload --bucket "$BUCKET" --key "$key" --upload-id "$id"
    done
    data_make destroy AUTO_APPROVE=1
    echo "dataset store $DATA_WS destroyed"
    ;;

  -h | --help | help)
    usage
    ;;

  *)
    usage >&2
    exit 2
    ;;
esac
