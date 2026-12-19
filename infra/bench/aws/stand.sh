#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SELF=$HERE/stand.sh
ROOT=$(cd "$HERE/../.." && pwd)
PLAYBOOK_DIR=$ROOT/ansible
SECRETS=${CDC_BENCH_SECRETS:-$PLAYBOOK_DIR/secrets.yml}
WARN_HOURS=${CDC_BENCH_WARN_HOURS:-6}

export AWS_RETRY_MODE=adaptive AWS_MAX_ATTEMPTS=8 AWS_PAGER=

usage() {
  cat <<'USAGE'
Usage: bench/aws/stand.sh SHAPE WORKSPACE COMMAND [args]

SHAPE      arm-article | fast-x86 | one-node | build
WORKSPACE  terraform workspace; must equal the cluster name of the shape (htap-cdc4, htap-cdc2, htap-as1, htap-cdcbuild)

Commands
  preflight [--placement P]       checks on the control machine, no AWS calls
  up [--proxy] [--yes] [--type NODE=TYPE]... [--volume NODE=IOPS:MBPS]...
                                  state file, quota check, plan, apply, inventory, ssh and cloud-init wait;
                                  --type and --volume start NODE with that instance type or gp3 IOPS and MB/s instead of the shape default
  inventory                       rewrite the per-stand inventory from terraform output
  provision [--placement P] [ansible args]   site.yml; records the ProxySQL placement
  placement P                     switch ProxySQL placement (tag proxysql only)
  bench ACTION [ansible args]     ansible bench role
  harness SCRIPT [args]           bench/*.sh over ssh, ProxySQL host taken from the recorded placement
  ssh ROLE [command...]           run a command on a node (source|replica|client|proxy|build)
  rsync ROLE [rsync args]         rsync with the stand's key and known_hosts through STATE_DIR/ssh_config (-e 'ssh -F FILE',
                                  which the macOS openrsync splits correctly); an argument that starts with ':' is a path on ROLE
  resize NODE=TYPE... | --reset   change instance types in place, re-run mariadb and engine tuning
  status                          local state only: age, placement, proxy flag; no AWS calls
  instances                       instances, volumes and security groups carrying the cluster tag
  leftovers                       like instances, exit 1 when billable resources exist, 3 when AWS cannot be queried
  quota [--extra-vcpus N] [--with NODE=TYPE]...   vCPU needed by the stand (optionally in a resized state, prx included when CDC_BENCH_PLAN_PROXY=true) against the on-demand quota
  awscheck                        credentials, key pair, instance type offerings and a subnet in the AZ
  count                           instances=N volumes=M for the cluster tag
  types                           node, instance type, volume size, iops, throughput of the planned stand
  script ROLE FILE                run a local script on a node through ssh stdin
  credcheck [MINUTES]             fail when the AWS credentials expire within MINUTES (default 90)
  arm HOURS                       schedule a power-off on every node (instances terminate on shutdown); re-arms an earlier timer
  ensure HOURS                    watchdog and node power-off timers for HOURS since up (restarts both when missing or different)
  grace MINUTES                   shorten the lifetime to MINUTES from now (a stand kept after a failure)
  rearm                           put the node power-off timers back for the current watchdog deadline (after instances were
                                  stopped and started); starts the watchdog for CDC_BENCH_MAX_HOURS when none is running
  watchdog HOURS | --until EPOCH  destroy the stand at the deadline under a fresh login shell; exits when the stand is gone
  sweep --yes                     last resort: terminate instances and delete available volumes tagged with the cluster
  down [--yes]                    destroy, then verify through terraform state and the AWS instance list

CDC_BENCH_AWS_ACCOUNT (the 12-digit account id) is required by every command that calls AWS or terraform or starts
the watchdog: up, inventory, resize, instances, leftovers, quota, awscheck, count, credcheck, ensure, grace, rearm,
watchdog, sweep, down. Terraform is pinned to that account and the aws cli identity is compared with it.
USAGE
}

[ $# -ge 3 ] || { usage >&2; exit 2; }
. "$HERE/login_env.sh"
. "$HERE/../lib/ssh_wait.sh"
relogin "$SELF" "$@"
SHAPE=$1
WORKSPACE=$2
CMD=$3
shift 3

die() { printf 'stand.sh: %s\n' "$*" >&2; exit 1; }
epoch() { date +%s; }

ENVDIR=$ROOT/terraform/envs/$SHAPE
[ -d "$ENVDIR" ] && [ "$SHAPE" != archive ] || { echo "unknown shape: $SHAPE" >&2; exit 2; }

tfvar() { sed -n "s/^$1 *= *\"\\(.*\\)\"/\\1/p" "$ENVDIR/terraform.tfvars" | head -1; }
CLUSTER=$(tfvar cluster)
REGION=$(tfvar region)
[ -n "$CLUSTER" ] && [ -n "$REGION" ] || die "cannot read cluster and region from $ENVDIR/terraform.tfvars"
case $CLUSTER in *[!a-z0-9-]* | twin-y*) die "cluster name '$CLUSTER' is not a plain lower-case name or belongs to another project; AWS filters would treat wildcards as patterns" ;; esac
export AWS_DEFAULT_REGION=$REGION AWS_REGION=$REGION
[ "$WORKSPACE" = "$CLUSTER" ] || die "workspace must equal the cluster name '$CLUSTER' (a second workspace of the shape would collide on ${CLUSTER}-sg)"

STATE_DIR=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WORKSPACE
STATE_FILE=$STATE_DIR/stand.env
INVENTORY=${CDC_BENCH_INVENTORY_DIR:-$PLAYBOOK_DIR/inventories/aws}/$WORKSPACE.yml
KNOWN_HOSTS=$STATE_DIR/known_hosts
OVERRIDES=$STATE_DIR/overrides.tfvars.json
mkdir -p "$STATE_DIR"

state_get() { [ -f "$STATE_FILE" ] && sed -n "s/^$1=//p" "$STATE_FILE" | head -1 || true; }
state_set() {
  local tmp="$STATE_FILE.tmp.$$"
  { [ -f "$STATE_FILE" ] && grep -v "^$1=" "$STATE_FILE"; printf '%s=%s\n' "$1" "$2"; } > "$tmp" || true
  mv "$tmp" "$STATE_FILE"
}
state_init() {
  [ -f "$STATE_FILE" ] && return 0
  printf 'SHAPE=%s\nWORKSPACE=%s\nCLUSTER=%s\nREGION=%s\nUP_AT=%s\nPLACEMENT=client\nPLACEMENT_OK=0\nPROXY=false\n' \
    "$SHAPE" "$WORKSPACE" "$CLUSTER" "$REGION" "$(epoch)" > "$STATE_FILE"
}
require_state() {
  [ -f "$STATE_FILE" ] || die "no state file $STATE_FILE: run '$SELF $SHAPE $WORKSPACE up' first"
  [ "$(state_get SHAPE)" = "$SHAPE" ] || die "state file belongs to shape $(state_get SHAPE), not $SHAPE"
  [ -f "$INVENTORY" ] || die "no inventory $INVENTORY: run '$SELF $SHAPE $WORKSPACE inventory'"
}

need_account() {
  case ${CDC_BENCH_AWS_ACCOUNT:-} in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) die "set CDC_BENCH_AWS_ACCOUNT to the 12-digit AWS account id this stand may use (got '${CDC_BENCH_AWS_ACCOUNT:-}'): '$CMD' calls AWS or starts the watchdog and never runs without the account pin" ;;
  esac
}

KEPT_TF_VARS="grafana_cidrs iam_instance_profile"
keep_tf_vars() {
  local v name saved
  for v in $KEPT_TF_VARS; do
    name=TF_VAR_$v
    if [ -n "${!name:-}" ]; then
      [ "$(state_get "$name")" = "${!name}" ] || state_set "$name" "${!name}"
    else
      saved=$(state_get "$name")
      if [ -n "$saved" ]; then export "$name=$saved"; fi
    fi
  done
}

TF_MAKE=(make -C "$ROOT/terraform" ENV="$SHAPE" TF_WORKSPACE="$WORKSPACE")
tf_make() {
  need_account
  [ -f "$OVERRIDES" ] && TF_MAKE_EXTRA=(VAR_FILE="$OVERRIDES") || TF_MAKE_EXTRA=()
  if [ "$(state_get PROXY)" = true ]; then export TF_VAR_enable_proxy=true; fi
  export TF_VAR_allowed_account_ids="[\"$CDC_BENCH_AWS_ACCOUNT\"]"
  if [ -n "${CDC_BENCH_BACKSTOP_HOURS:-}" ]; then export TF_VAR_max_lifetime_minutes=$(( CDC_BENCH_BACKSTOP_HOURS * 60 )); fi
  if [ -f "$STATE_FILE" ]; then keep_tf_vars; fi
  "${TF_MAKE[@]}" ${TF_MAKE_EXTRA[@]+"${TF_MAKE_EXTRA[@]}"} "$@"
}

aws_cli() { aws --region "$REGION" "$@"; }

account_ok() {
  local acct
  acct=$(aws_cli sts get-caller-identity --query Account --output text) || { echo "stand.sh: AWS credentials are missing or expired" >&2; return 1; }
  if [ "$acct" != "$CDC_BENCH_AWS_ACCOUNT" ]; then
    echo "stand.sh: the credentials belong to account $acct, not to CDC_BENCH_AWS_ACCOUNT=$CDC_BENCH_AWS_ACCOUNT: nothing was queried or changed" >&2
    return 1
  fi
}

write_overrides() {
  python3 - "$OVERRIDES" "$@" <<'PY'
import json, os, re, sys
path = sys.argv[1]
data = json.load(open(path)) if os.path.exists(path) else {}
types = data.get("instance_type_overrides", {})
volumes = data.get("volume_overrides", {})
for a in sys.argv[2:]:
    k, _, v = a.partition("=")
    if not k or not v:
        sys.exit("bad argument " + a)
    if k.startswith("volume:"):
        m = re.fullmatch(r"(\d+):(\d+)", v)
        if not m:
            sys.exit("bad volume " + a + ": give NODE=IOPS:MBPS")
        volumes[k[len("volume:"):]] = {"volume_iops": int(m.group(1)), "volume_throughput": int(m.group(2))}
    else:
        types[k] = v
out = {"instance_type_overrides": types}
if volumes:
    out["volume_overrides"] = volumes
json.dump(out, open(path, "w"))
PY
}

vcpus_of() {
  local size=${1#*.} n
  case $size in
    nano|micro|small|medium|large) n=2 ;; xlarge) n=4 ;; metal*) n=448 ;; *xlarge) n=$(( ${size%xlarge} * 4 )) ;; *) n=448 ;;
  esac
  echo "$n"
}

planned_types() {
  local proxy
  proxy=$(state_get PROXY)
  if [ "$proxy" != true ] && [ "${CDC_BENCH_PLAN_PROXY:-false}" = true ]; then proxy=true; fi
  python3 - "$ENVDIR/terraform.tfvars" "$OVERRIDES" "$proxy" "$ENVDIR/variables.tf" "${PLAN_WITH:-}" <<'PY'
import json, os, re, sys
tfvars, ovr, proxy, variables, with_ = sys.argv[1:6]
text = open(tfvars).read()
nodes = {}
for m in re.finditer(r'^\s*(\w+)\s*=\s*\{([^{}]*)\}', text, re.M):
    body = m.group(2)
    t = re.search(r'instance_type\s*=\s*"([^"]+)"', body)
    if not t:
        continue
    def num(name, default):
        n = re.search(name + r'\s*=\s*(\d+)', body)
        return n.group(1) if n else default
    nodes[m.group(1)] = [t.group(1), num("volume_size", "40"), num("volume_iops", "3000"), num("volume_throughput", "125")]
if proxy == "true":
    v = open(variables).read()
    m = re.search(r'variable "proxy_instance_type".*?default\s*=\s*"([^"]+)"', v, re.S)
    if m:
        nodes["prx"] = [m.group(1), "40", "3000", "125"]
if os.path.exists(ovr):
    data = json.load(open(ovr))
    for k, t in data.get("instance_type_overrides", {}).items():
        if k in nodes:
            nodes[k][0] = t
    for k, v in data.get("volume_overrides", {}).items():
        if k in nodes:
            nodes[k][2] = str(v["volume_iops"])
            nodes[k][3] = str(v["volume_throughput"])
for item in with_.split():
    k, _, t = item.partition("=")
    if k.startswith("volume:") and k[7:] in nodes and t.count(":") == 1:
        nodes[k[7:]][2], nodes[k[7:]][3] = t.split(":")
    elif k in nodes and t:
        nodes[k][0] = t
for k, v in nodes.items():
    print(k, *v)
PY
}

sum_vcpus() {
  local t
  while read -r -a types; do
    for t in ${types[@]+"${types[@]}"}; do vcpus_of "$t"; done
  done | awk '{s+=$1} END{print s+0}'
}

needed_vcpus() {
  local total=0 t
  while read -r _ t _; do total=$((total + $(vcpus_of "$t"))); done < <(planned_types)
  echo "$total"
}

account_vcpus() {
  local out
  out=$(aws_cli cloudwatch get-metric-statistics --namespace AWS/Usage --metric-name ResourceCount \
    --dimensions Name=Type,Value=Resource Name=Resource,Value=vCPU Name=Service,Value=EC2 Name=Class,Value=Standard/OnDemand \
    --start-time "$(python3 -c 'import datetime; print((datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=20)).strftime("%Y-%m-%dT%H:%M:%SZ"))')" \
    --end-time "$(python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))')" \
    --period 300 --statistics Maximum --query 'Datapoints[].Maximum' --output text 2>/dev/null) || out=
  out=$(printf '%s\n' "$out" | tr -s '[:space:]' '\n' | awk 'NF && $1 + 0 >= 0 {if ($1 + 0 > m) m = $1 + 0; seen = 1} END {if (seen) printf "%d", m}')
  if [ -n "$out" ]; then echo "$out"; return 0; fi
  echo "WARN  the AWS/Usage vCPU metric is not readable: counting vCPUs by instance type instead (types only, nothing else is read or printed)" >&2
  aws_cli ec2 describe-instances --filters Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceType' --output text | sum_vcpus
}

quota_check() {
  local extra=${1:-0} need have used own
  command -v aws >/dev/null || { echo "WARN  aws cli missing: vCPU quota not checked" >&2; return 0; }
  account_ok || return 1
  need=$(( $(needed_vcpus) + extra ))
  have=$(aws_cli service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query 'Quota.Value' --output text 2>/dev/null) || {
    echo "WARN  cannot read the on-demand vCPU quota (permission or credentials); need $need vCPU" >&2; return 0; }
  used=$(account_vcpus) || { echo "FAIL  cannot determine how many vCPUs the account already uses" >&2; return 1; }
  own=$(aws_cli ec2 describe-instances --filters "Name=tag:cluster,Values=$CLUSTER" Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceType' --output text | sum_vcpus) || own=0
  used=$(( used - own ))
  if [ "$used" -lt 0 ]; then used=0; fi
  echo "vCPU: stand needs $need; instances of other clusters in the account occupy $used (this stand's own $own are not counted); quota ${have%.*} (L-1216C47A, all standard families, Graviton included)"
  if [ $(( need + used )) -gt "${have%.*}" ]; then
    echo "FAIL  quota exceeded: $need needed + $used already running elsewhere = $(( need + used )) > ${have%.*}; request an increase of L-1216C47A or stop the other instances (this tool never touches them)" >&2
    return 1
  fi
}

export_ssh_env() {
  if [ -z "${BENCH_SSH_KEY:-}" ] && [ -n "${ANSIBLE_PRIVATE_KEY_FILE:-}" ]; then export BENCH_SSH_KEY=$ANSIBLE_PRIVATE_KEY_FILE; fi
  if [ -n "${BENCH_SSH_KEY:-}" ]; then export ANSIBLE_PRIVATE_KEY_FILE=$BENCH_SSH_KEY; fi
  export BENCH_SSH_KNOWN_HOSTS=$KNOWN_HOSTS
  export ANSIBLE_HOST_KEY_CHECKING=False
}

secrets_args() {
  [ -f "$SECRETS" ] || die "no secrets file: $SECRETS"
  printf '%s\n' -e "@$SECRETS"
}

make_inventory() {
  local before after
  before=$(grep -h instance_id "$INVENTORY" 2>/dev/null | sort || true)
  ( cd "$ROOT" && TF_VAR_enable_proxy=$(state_get PROXY) python3 ansible/inventory/from_terraform.py --env "$SHAPE" --workspace "$WORKSPACE" --output "$INVENTORY" --allow-missing-groups )
  [ -f "$INVENTORY" ] || die "inventory was not written"
  after=$(grep -h instance_id "$INVENTORY" | sort)
  if [ "$before" != "$after" ]; then rm -f "$KNOWN_HOSTS"; fi
  assert_inventory
  echo "inventory written to $INVENTORY"
}

inv_json() { ( cd "$PLAYBOOK_DIR" && ansible-inventory -i "$INVENTORY" --list ); }

assert_inventory() {
  inv_json | python3 -c '
import json, sys
data = json.load(sys.stdin)
want = sys.argv[1]
clusters = {h.get("cluster", "") for h in data["_meta"]["hostvars"].values()}
if clusters != {want}:
    sys.exit("inventory cluster %s does not match %s" % (sorted(clusters), want))
' "$CLUSTER" || die "inventory does not belong to $CLUSTER"
}

host_of() {
  inv_json | python3 -c '
import json, sys
data = json.load(sys.stdin)
hosts = data.get(sys.argv[1], {}).get("hosts", [])
if hosts:
    v = data["_meta"]["hostvars"][hosts[0]]
    print("%s@%s" % (v.get("ansible_user", "ubuntu"), v["ansible_host"]))
' "$1"
}

ansible_run() {
  ( cd "$PLAYBOOK_DIR" && ansible-playbook -i "$INVENTORY" "$@" )
}

check_limit() {
  local prev=
  for a in "$@"; do
    if [ "$prev" = --limit ] || [ "$prev" = -l ]; then
      n=$( ( cd "$PLAYBOOK_DIR" && ansible -i "$INVENTORY" "$a" --list-hosts 2>/dev/null ) | sed -n 's/.*hosts (\([0-9]*\)).*/\1/p')
      [ "${n:-0}" -gt 0 ] || die "--limit $a matches no host of $WORKSPACE"
    fi
    prev=$a
  done
}

proxysql_host() {
  case $(state_get PLACEMENT) in
    source) host_of source ;;
    dedicated) host_of proxy ;;
    *) host_of client ;;
  esac
}

node_ssh() {
  local role=$1 host
  shift
  host=$(host_of "$role")
  [ -n "$host" ] || die "no $role node in the inventory"
  local opts=(-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$KNOWN_HOSTS" -o ServerAliveInterval=30)
  if [ -n "${BENCH_SSH_KEY:-}" ]; then opts+=(-i "$BENCH_SSH_KEY"); fi
  ssh_reachable ssh "${opts[@]}" "$host" || return 255
  ssh "${opts[@]}" -n "$host" "$@"
}

wait_nodes() {
  echo "waiting for ssh and cloud-init"
  ( cd "$PLAYBOOK_DIR" && ansible -i "$INVENTORY" all -m ansible.builtin.wait_for_connection -a 'timeout=420 delay=5' )
  ( cd "$PLAYBOOK_DIR" && ansible -i "$INVENTORY" all -m ansible.builtin.shell -a 'timeout 600 cloud-init status --wait >/dev/null; rc=$?; [ $rc -eq 0 ] || [ $rc -eq 2 ]' )
}

leftovers() {
  command -v aws >/dev/null || { echo "aws cli is not installed: cannot verify" >&2; return 3; }
  local inst vols sgs
  account_ok || return 3
  inst=$(aws_cli ec2 describe-instances --filters "Name=tag:cluster,Values=$CLUSTER" Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped \
    --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name,LaunchTime]' --output text) || return 3
  vols=$(aws_cli ec2 describe-volumes --filters "Name=tag:cluster,Values=$CLUSTER" Name=status,Values=creating,available,in-use,error --query 'Volumes[].[VolumeId,Size,State]' --output text) || return 3
  sgs=$(aws_cli ec2 describe-security-groups --filters "Name=tag:cluster,Values=$CLUSTER" --query 'SecurityGroups[].[GroupId,GroupName]' --output text) || return 3
  printf 'instances:\n%s\nvolumes:\n%s\nsecurity groups:\n%s\n' "${inst:-none}" "${vols:-none}" "${sgs:-none}"
  if [ -n "$inst$vols" ]; then return 1; fi
  return 0
}

watchdog_pid() {
  local p line
  p=$(cat "$STATE_DIR/watchdog.pid" 2>/dev/null) || return 1
  case $p in '' | *[!0-9]*) return 1 ;; esac
  line=$(ps -ww -o command= -p "$p" 2>/dev/null) || return 1
  case $line in *" $SHAPE $WORKSPACE watchdog"*) echo "$p" ;; *) return 1 ;; esac
}

watchdog_alive() { watchdog_pid > /dev/null; }

watchdog_stop() {
  local p
  if p=$(watchdog_pid); then kill "$p" 2>/dev/null || true; fi
  rm -f "$STATE_DIR/watchdog.pid"
}

watchdog_start() {
  ( perl -e '$SIG{$_} = "DEFAULT" for qw(INT TERM HUP PIPE); setpgrp(0, 0); exec @ARGV or die "exec $ARGV[0]: $!\n"' \
      nohup "$SELF" "$SHAPE" "$WORKSPACE" watchdog "$@" > /dev/null 2>&1 < /dev/null & )
}

arm_until() {
  local until=$1 minutes role
  minutes=$(( (until - $(epoch)) / 60 ))
  [ "$minutes" -ge 5 ] || die "arm: only $minutes min to the deadline"
  for role in source replica client proxy build; do
    [ -n "$(host_of "$role")" ] || continue
    node_ssh "$role" "sudo -n shutdown -c >/dev/null 2>&1; sudo -n shutdown -P +$minutes 'cdc-bench max lifetime' >/dev/null 2>&1 && echo armed $role"
  done
  state_set ARMED_UNTIL "$until"
  rm -f "${STATE_DIR:?}/unarmed-alarm"
}

case $CMD in
  up | inventory | resize | instances | leftovers | quota | awscheck | count | credcheck | ensure | grace | rearm | watchdog | sweep | down) need_account ;;
esac

case $CMD in
  preflight)
    exec "$HERE/preflight.sh" --shape "$SHAPE" "$@"
    ;;

  up)
    proxy=false
    yes=0
    types=()
    while [ $# -gt 0 ]; do
      case $1 in
        --proxy) proxy=true; shift ;;
        --yes) yes=1; shift ;;
        --type) [ -n "${2:-}" ] || { echo "--type needs NODE=TYPE" >&2; exit 2; }; types+=("$2"); shift 2 ;;
        --volume) [ -n "${2:-}" ] || { echo "--volume needs NODE=IOPS:MBPS" >&2; exit 2; }; types+=("volume:$2"); shift 2 ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
      esac
    done
    if [ "$proxy" = true ] && [ "$SHAPE" != arm-article ] && [ "$SHAPE" != fast-x86 ]; then die "--proxy is only available for arm-article and fast-x86"; fi
    "$HERE/preflight.sh" --shape "$SHAPE"
    state_init
    if [ "$("$SELF" "$SHAPE" "$WORKSPACE" count 2>/dev/null)" = "instances=0 volumes=0" ]; then
      state_set UP_AT "$(epoch)"
      state_set WATCHDOG_DEADLINE ""
      state_set ARMED_UNTIL ""
      for v in $KEPT_TF_VARS; do [ -z "$(state_get "TF_VAR_$v")" ] || state_set "TF_VAR_$v" ""; done
    fi
    state_set AWS_PROFILE_USED "${AWS_PROFILE:-}"
    if [ "$proxy" = true ]; then state_set PROXY true; fi
    if [ "$("$SELF" "$SHAPE" "$WORKSPACE" count 2>/dev/null)" = "instances=0 volumes=0" ]; then
      rm -f "$OVERRIDES"
      [ ${#types[@]} -eq 0 ] || write_overrides "${types[@]}"
    elif [ ${#types[@]} -gt 0 ]; then
      before=$(cat "$OVERRIDES" 2>/dev/null || true)
      cp -p "$OVERRIDES" "$OVERRIDES.up" 2>/dev/null || rm -f "$OVERRIDES.up"
      write_overrides "${types[@]}"
      if [ "$(cat "$OVERRIDES")" != "$before" ]; then
        if [ -f "$OVERRIDES.up" ]; then mv "$OVERRIDES.up" "$OVERRIDES"; else rm -f "$OVERRIDES"; fi
        die "the stand is already up with other instance types (${before:-shape defaults}): change running nodes with resize"
      fi
      rm -f "$OVERRIDES.up"
    fi
    export_ssh_env
    "$SELF" "$SHAPE" "$WORKSPACE" awscheck
    max_hours=${CDC_BENCH_MAX_HOURS:-12}
    export CDC_BENCH_BACKSTOP_HOURS=$(( max_hours + 2 ))
    if ! watchdog_alive; then watchdog_start "$max_hours"; fi
    tf_make NEW_WORKSPACE=1 plan
    if [ "$yes" -ne 1 ]; then
      printf 'Apply this plan? It starts billable instances. Type yes: '
      read -r answer
      [ "$answer" = yes ] || { echo "not applied"; exit 1; }
    fi
    tf_make NEW_WORKSPACE=1 apply
    make_inventory
    wait_nodes
    "$SELF" "$SHAPE" "$WORKSPACE" ensure "$max_hours"
    echo "STAND IS RUNNING AND BILLING since $(state_get UP_AT): destroy it with '$SELF $SHAPE $WORKSPACE down'"
    ;;

  inventory)
    state_init
    make_inventory
    ;;

  provision)
    require_state
    export_ssh_env
    placement=$(state_get PLACEMENT)
    args=()
    while [ $# -gt 0 ]; do
      case $1 in
        --placement) placement=${2:-}; shift 2 ;;
        *) args+=("$1"); shift ;;
      esac
    done
    for a in ${args[@]+"${args[@]}"}; do
      case $a in *proxysql_placement*) die "do not pass proxysql_placement: use --placement P" ;; esac
    done
    case $placement in source | dedicated | client) ;; *) die "placement must be source, dedicated or client" ;; esac
    if [ "$placement" = dedicated ] && [ -z "$(host_of proxy)" ]; then die "dedicated placement needs the proxy node: '$SELF $SHAPE $WORKSPACE up --proxy'"; fi
    if [ "$placement" != "$(state_get PLACEMENT)" ]; then state_set PLACEMENT "$placement"; state_set PLACEMENT_OK 0; fi
    check_limit ${args[@]+"${args[@]}"}
    secrets=$(secrets_args)
    # shellcheck disable=SC2086
    profile=article_arm
    [ "$SHAPE" = fast-x86 ] && profile=fast_x86
    ansible_run playbooks/site.yml $secrets -e "proxysql_placement=$placement" -e "mariadb_source_profile=$profile" ${args[@]+"${args[@]}"}
    state_set PLACEMENT_OK 1
    ;;

  placement)
    [ $# -eq 1 ] || { echo "placement needs source, dedicated or client" >&2; exit 2; }
    exec "$SELF" "$SHAPE" "$WORKSPACE" provision --placement "$1" --tags proxysql
    ;;

  bench)
    require_state
    export_ssh_env
    [ $# -ge 1 ] || { echo "bench needs an action" >&2; exit 2; }
    action=$1
    shift
    check_limit "$@"
    secrets=$(secrets_args)
    # shellcheck disable=SC2086
    ansible_run playbooks/bench.yml $secrets -e "bench_action=$action" -e "proxysql_placement=$(state_get PLACEMENT)" "$@"
    ;;

  harness)
    require_state
    export_ssh_env
    [ $# -ge 1 ] || { echo "harness needs a script name" >&2; exit 2; }
    script=$1
    shift
    case $script in
      run_cdc_apply.sh | run_proxysql.sh | run_queries.sh | toggle_series.sh) ;;
      *) echo "unknown harness script: $script" >&2; exit 2 ;;
    esac
    placement=$(state_get PLACEMENT)
    [ "$(state_get PLACEMENT_OK)" = 1 ] || die "ProxySQL placement $placement was not provisioned successfully: run '$SELF $SHAPE $WORKSPACE placement $placement'"
    if [ -n "${CDC_BENCH_PROXYSQL_PLACEMENT:-}" ] && [ "$CDC_BENCH_PROXYSQL_PLACEMENT" != "$placement" ]; then
      die "CDC_BENCH_PROXYSQL_PLACEMENT=$CDC_BENCH_PROXYSQL_PLACEMENT but the stand was provisioned with $placement"
    fi
    export BENCH_TRANSPORT=ssh
    export BENCH_SSH_HOST_SOURCE BENCH_SSH_HOST_REPLICA BENCH_SSH_HOST_CLIENT BENCH_SSH_HOST_PROXYSQL
    BENCH_SSH_HOST_SOURCE=$(host_of source)
    BENCH_SSH_HOST_REPLICA=$(host_of replica)
    BENCH_SSH_HOST_CLIENT=$(host_of client)
    BENCH_SSH_HOST_PROXYSQL=$(proxysql_host)
    [ -n "$BENCH_SSH_HOST_PROXYSQL" ] || die "no host for ProxySQL placement $placement"
    export CDC_BENCH_PROXYSQL_PLACEMENT=$placement
    export BENCH_SOURCE_CONTAINER=source BENCH_REPLICA_CONTAINER=replica BENCH_CLIENT_CONTAINER=client BENCH_PROXYSQL_CONTAINER=proxysql
    base=$STATE_DIR
    export BENCH_ARTIFACTS_ROOT=$base/bench
    export BENCH_STATE_DIR=$base/bench-state
    envfile=$base/bench.env
    ( umask 077
      python3 - "$SECRETS" > "$envfile" <<'PY'
import re, sys
want = {"bench_password": "BENCH_PASSWORD", "monitor_password": "MONITOR_PASSWORD", "proxy_admin_password": "PROXYSQL_ADMIN_PASSWORD"}
for line in open(sys.argv[1]):
    m = re.match(r'^(\w+):\s*(.*?)\s*$', line)
    if m and m.group(1) in want:
        value = m.group(2)
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        print("%s='%s'" % (want[m.group(1)], value.replace("'", "'\\''")))
PY
    )
    export BENCH_ENV_FILE=$envfile
    export ARTIFACTS=${ARTIFACTS:-$BENCH_ARTIFACTS_ROOT}
    exec bash "$ROOT/bench/$script" "$@"
    ;;

  ssh)
    require_state
    export_ssh_env
    [ $# -ge 1 ] || { echo "ssh needs a role" >&2; exit 2; }
    role=$1
    shift
    node_ssh "$role" "$@"
    ;;

  resize)
    require_state
    export_ssh_env
    cp -p "$OVERRIDES" "$OVERRIDES.resize" 2>/dev/null || rm -f "$OVERRIDES.resize"
    if [ "${1:-}" = --reset ]; then
      rm -f "$OVERRIDES"
    else
      [ $# -ge 1 ] || { echo "resize needs NODE=TYPE or --reset" >&2; exit 2; }
      write_overrides "$@"
    fi
    if ! quota_check 0; then
      if [ -f "$OVERRIDES.resize" ]; then mv "$OVERRIDES.resize" "$OVERRIDES"; else rm -f "$OVERRIDES"; fi
      die "quota check failed, the previous instance types are kept"
    fi
    rm -f "$OVERRIDES.resize"
    tf_make plan
    state_set ARMED_UNTIL ""
    set +e
    ( set -e; tf_make apply; make_inventory; wait_nodes )
    resize_rc=$?
    if [ "$resize_rc" -ne 0 ]; then
      echo "stand.sh: resize failed (rc=$resize_rc): refreshing the inventory and arming the node power-off timers again" >&2
      ( set -e; make_inventory ) >&2
      [ "$?" -eq 0 ] || echo "stand.sh: the inventory could not be refreshed; arming by the previous one" >&2
    fi
    set -e
    if ! "$SELF" "$SHAPE" "$WORKSPACE" rearm; then
      printf '%s resize rc=%s: a stopped and started node has lost its power-off timer and arming it again failed\n' "$(date -u +%FT%TZ)" "$resize_rc" > "$STATE_DIR/unarmed-alarm"
      echo "stand.sh: NODES OF $WORKSPACE MAY HAVE NO POWER-OFF TIMER: the resize stops and starts instances, which drops the timer, and arming them again failed. Only the watchdog on this machine destroys the stand now. Run '$SELF $SHAPE $WORKSPACE rearm' as soon as the nodes answer, or '$SELF $SHAPE $WORKSPACE down'" >&2
      exit 1
    fi
    if [ "$resize_rc" -ne 0 ]; then die "resize failed (rc=$resize_rc); the watchdog and the node power-off timers are in place again. Some nodes may already have the new type: fix the cause and run resize again"; fi
    "$SELF" "$SHAPE" "$WORKSPACE" provision --tags mariadb,engine
    ;;

  status)
    if [ -f "$STATE_FILE" ]; then
      up=$(state_get UP_AT)
      hours=$(( ($(epoch) - up) / 3600 ))
      cat "$STATE_FILE"
      echo "AGE_HOURS=$hours"
      [ -f "$OVERRIDES" ] && echo "OVERRIDES=$(cat "$OVERRIDES")"
      [ -f "$STATE_DIR/unarmed-alarm" ] && echo "WARNING: $(cat "$STATE_DIR/unarmed-alarm"): run '$SELF $SHAPE $WORKSPACE rearm' or down"
      if [ "$hours" -ge "$WARN_HOURS" ]; then echo "WARNING: running for ${hours} h, destroy it if the measurements are done"; fi
    else
      echo "no state file for $SHAPE/$WORKSPACE on this machine"
    fi
    ;;

  instances)
    leftovers || true
    ;;

  leftovers)
    leftovers
    ;;

  awscheck)
    command -v aws >/dev/null || die "aws cli is not installed"
    fails=0
    acct=$(aws_cli sts get-caller-identity --query Account --output text) || die "AWS credentials are missing or expired"
    [ "$CDC_BENCH_AWS_ACCOUNT" = "$acct" ] || die "account $acct differs from CDC_BENCH_AWS_ACCOUNT=$CDC_BENCH_AWS_ACCOUNT"
    echo "PASS  account $acct, region $REGION"
    key=${TF_VAR_key_name:-$(cat "$ENVDIR"/terraform.tfvars "$ENVDIR"/*.auto.tfvars 2>/dev/null | sed -n 's/^ *key_name *= *"\(.*\)"/\1/p' | head -1)}
    if [ -n "$key" ] && aws_cli ec2 describe-key-pairs --key-names "$key" >/dev/null 2>&1; then echo "PASS  key pair $key"; else echo "FAIL  key pair '$key' not found in $REGION"; fails=$((fails + 1)); fi
    az=$(tfvar az)
    while read -r _ t _; do
      n=$(aws_cli ec2 describe-instance-type-offerings --location-type availability-zone --filters "Name=instance-type,Values=$t" "Name=location,Values=$az" --query 'length(InstanceTypeOfferings)' --output text) || n=0
      if [ "$n" = 1 ]; then echo "PASS  $t offered in $az"; else echo "FAIL  $t is not offered in $az"; fails=$((fails + 1)); fi
    done < <(planned_types)
    n=$(aws_cli ec2 describe-subnets --filters "Name=availability-zone,Values=$az" "Name=default-for-az,Values=true" --query 'length(Subnets)' --output text) || n=0
    if [ "$n" -ge 1 ]; then echo "PASS  default subnet in $az"; else echo "FAIL  no default subnet in $az"; fails=$((fails + 1)); fi
    quota_check 0 || fails=$((fails + 1))
    [ "$fails" -eq 0 ]
    ;;

  credcheck)
    minutes=${1:-90}
    account_ok || exit 1
    ctype=$(aws configure list 2>/dev/null | awk '$1 == "access_key" {print $3}')
    if [ -n "${AWS_CREDENTIAL_EXPIRATION:-}" ]; then
      exp=$AWS_CREDENTIAL_EXPIRATION
    else
      case $ctype in
        sso | assume-role | assume-role-with-web-identity | login | custom-process | iam-role | container-role | process)
          echo "credentials of type $ctype are refreshed by the cli; only an expired login session stops a step (checked: sts answers)"
          exit 0
          ;;
      esac
      exp=
      if exp=$(aws configure export-credentials --format process 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("Expiration",""))'); then :; else
        echo "WARN  cannot read the credential expiry; treating it as unlimited (type ${ctype:-unknown})" >&2
        exit 0
      fi
    fi
    if [ -n "$exp" ]; then
      left=$(python3 -c 'import datetime,sys; e=datetime.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")); print(int((e-datetime.datetime.now(datetime.timezone.utc)).total_seconds()//60))' "$exp")
      echo "credentials expire in $left min"
      [ "$left" -ge "$minutes" ] || die "credentials expire in $left min, need $minutes: log in again"
    else
      echo "credentials have no expiry"
    fi
    ;;

  arm)
    require_state
    export_ssh_env
    hours=${1:?arm needs HOURS}
    arm_until $(( $(epoch) + hours * 3600 ))
    ;;

  ensure)
    require_state
    export_ssh_env
    hours=${1:?ensure needs HOURS}
    want=$(( $(state_get UP_AT) + hours * 3600 ))
    [ "$(epoch)" -lt "$want" ] || die "the maximum lifetime of $hours h has already passed"
    if ! watchdog_alive || [ "$(state_get WATCHDOG_DEADLINE)" != "$want" ]; then
      watchdog_stop
      watchdog_start --until "$want"
      echo "watchdog restarted for $(date -u -d "@$want" +%FT%TZ 2>/dev/null || date -u -r "$want" +%FT%TZ)"
    fi
    node_want=$(( want + 7200 ))
    armed=$(state_get ARMED_UNTIL)
    if [ -z "$armed" ] || [ $(( armed > node_want ? armed - node_want : node_want - armed )) -gt 900 ]; then arm_until "$node_want"; fi
    ;;

  rearm)
    require_state
    export_ssh_env
    deadline=$(state_get WATCHDOG_DEADLINE)
    if watchdog_alive && [ -n "$deadline" ] && [ "$deadline" -gt $(( $(epoch) + 300 )) ]; then
      arm_until $(( deadline + 7200 ))
    else
      state_set ARMED_UNTIL ""
      exec "$SELF" "$SHAPE" "$WORKSPACE" ensure "${CDC_BENCH_MAX_HOURS:-12}"
    fi
    ;;

  grace)
    require_state
    export_ssh_env
    minutes=${1:?grace needs MINUTES}
    want=$(( $(epoch) + minutes * 60 ))
    cap=$(( $(state_get UP_AT) + ${CDC_BENCH_MAX_HOURS:-12} * 3600 ))
    if [ "$want" -gt "$cap" ]; then want=$cap; fi
    [ "$want" -gt $(( $(epoch) + 300 )) ] || { echo "the maximum lifetime is used up: the stand is destroyed at the existing deadline" >&2; exit 0; }
    watchdog_stop
    watchdog_start --until "$want"
    arm_until $(( want + 3600 ))
    echo "the stand will be destroyed in $(( (want - $(epoch)) / 60 )) min unless the campaign resumes (never later than the maximum lifetime)"
    ;;

  sweep)
    [ "${1:-}" = --yes ] || die "sweep terminates every instance and deletes every available volume tagged cluster=$CLUSTER: pass --yes"
    account_ok || exit 3
    ids=$(aws_cli ec2 describe-instances --filters "Name=tag:cluster,Values=$CLUSTER" Name=instance-state-name,Values=pending,running,stopping,stopped \
      --query "Reservations[].Instances[].[InstanceId,Tags[?Key=='cluster']|[0].Value]" --output text | awk -v c="$CLUSTER" '$2 == c {print $1}') || exit 3
    if [ -n "$ids" ]; then
      # shellcheck disable=SC2086
      aws_cli ec2 terminate-instances --instance-ids $ids --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output text
    fi
    vols=$(aws_cli ec2 describe-volumes --filters "Name=tag:cluster,Values=$CLUSTER" Name=status,Values=available --query 'Volumes[].VolumeId' --output text) || exit 3
    for v in $vols; do aws_cli ec2 delete-volume --volume-id "$v" && echo "deleted $v"; done
    echo "run '$SELF $SHAPE $WORKSPACE leftovers' once the instances have terminated"
    ;;

  count)
    account_ok || exit 3
    inst=$(aws_cli ec2 describe-instances --filters "Name=tag:cluster,Values=$CLUSTER" Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped \
      --query 'length(Reservations[].Instances[])' --output text) || exit 3
    vols=$(aws_cli ec2 describe-volumes --filters "Name=tag:cluster,Values=$CLUSTER" Name=status,Values=creating,available,in-use,error \
      --query 'length(Volumes)' --output text) || exit 3
    echo "instances=$inst volumes=$vols"
    ;;

  types)
    planned_types
    ;;

  script)
    require_state
    export_ssh_env
    role=${1:?script needs a role}
    file=${2:?script needs a file}
    host=$(host_of "$role")
    [ -n "$host" ] || die "no $role node in the inventory"
    opts=(-o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$KNOWN_HOSTS" -o ServerAliveInterval=30)
    if [ -n "${BENCH_SSH_KEY:-}" ]; then opts+=(-i "$BENCH_SSH_KEY"); fi
    ssh_reachable ssh "${opts[@]}" "$host" || exit 255
    ssh "${opts[@]}" "$host" 'bash -s' < "$file"
    ;;

  rsync)
    require_state
    export_ssh_env
    role=${1:?rsync needs a role}
    shift
    host=$(host_of "$role")
    [ -n "$host" ] || die "no $role node in the inventory"
    cfg=$STATE_DIR/ssh_config
    for p in "$cfg" "$KNOWN_HOSTS" "${BENCH_SSH_KEY:-}"; do
      case $p in *[[:space:]]*) die "rsync: '$p' contains whitespace, which the ssh -e command of rsync cannot carry" ;; esac
    done
    {
      echo "Host *"
      echo "  BatchMode yes"
      echo "  ConnectTimeout 15"
      echo "  StrictHostKeyChecking accept-new"
      echo "  UserKnownHostsFile $KNOWN_HOSTS"
      echo "  ServerAliveInterval 30"
      if [ -n "${BENCH_SSH_KEY:-}" ]; then echo "  IdentityFile $BENCH_SSH_KEY"; fi
      echo "  Include ~/.ssh/config"
    } > "$cfg.tmp"
    mv "$cfg.tmp" "$cfg"
    ssh_reachable ssh -F "$cfg" "$host" || exit 255
    rsh="ssh -F $cfg"
    args=()
    for a in "$@"; do
      case $a in :*) args+=("$host$a") ;; *) args+=("$a") ;; esac
    done
    rsync -e "$rsh" ${args[@]+"${args[@]}"}
    ;;

  quota)
    extra=0
    PLAN_WITH=
    while [ $# -gt 0 ]; do
      case $1 in
        --extra-vcpus) extra=${2:-0}; shift 2 ;;
        --with) PLAN_WITH="$PLAN_WITH ${2:?--with needs NODE=TYPE}"; shift 2 ;;
        *) echo "unknown option $1" >&2; exit 2 ;;
      esac
    done
    export PLAN_WITH
    quota_check "$extra"
    ;;

  watchdog)
    [ -n "$(state_get UP_AT)" ] || die "no running stand"
    if [ "${1:-}" = --until ]; then deadline=${2:?--until needs an epoch}; hours=0
    else hours=${1:?watchdog needs HOURS or --until EPOCH}; deadline=$(( $(state_get UP_AT) + hours * 3600 )); fi
    echo "$$" > "$STATE_DIR/watchdog.pid"
    state_set WATCHDOG_DEADLINE "$deadline"
    fresh=()
    if [ "${CDC_BENCH_LOGIN_SHELL:-auto}" != none ] && [ "$(uname -s)" = Darwin ]; then
      fresh=(env -u CDC_BENCH_LOGIN_DONE -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN -u AWS_PROFILE)
      if [ -n "$(state_get AWS_PROFILE_USED)" ]; then fresh+=("AWS_PROFILE=$(state_get AWS_PROFILE_USED)"); fi
    fi
    while [ -f "$STATE_FILE" ]; do
      if [ "$(epoch)" -ge "$deadline" ]; then
        echo "$(date -u +%FT%TZ) deadline reached, destroying" >> "$STATE_DIR/watchdog.log"
        if ${fresh[@]+"${fresh[@]}"} "$SELF" "$SHAPE" "$WORKSPACE" down --yes >> "$STATE_DIR/watchdog.log" 2>&1; then
          echo "destroyed by watchdog at $(date -u +%FT%TZ)" > "$STATE_DIR/destroyed-by-watchdog"
          rm -f "$STATE_DIR/watchdog-alarm" "$STATE_DIR/watchdog.pid"
          exit 0
        fi
        failed=$(( ${failed:-0} + 1 ))
        echo "watchdog destroy FAILED ($failed) at $(date -u +%FT%TZ), retrying in 5 min" | tee -a "$STATE_DIR/watchdog.log" > "$STATE_DIR/watchdog-alarm"
        if [ "$failed" -ge 3 ]; then
          echo "$(date -u +%FT%TZ) $failed failed destroys: removing the resources by exact tag" >> "$STATE_DIR/watchdog.log"
          ${fresh[@]+"${fresh[@]}"} "$SELF" "$SHAPE" "$WORKSPACE" sweep --yes >> "$STATE_DIR/watchdog.log" 2>&1 || true
        fi
        sleep 300
        continue
      fi
      sleep 60
    done
    rm -f "$STATE_DIR/watchdog.pid"
    ;;

  down)
    yes=0
    for a in "$@"; do
      case $a in
        --yes) yes=1 ;;
        *) echo "unknown option $a" >&2; exit 2 ;;
      esac
    done
    export_ssh_env
    rc=0
    no_workspace=0
    if ! grep -q 'backend "s3"' "$ENVDIR/backend.tf" 2>/dev/null && [ ! -d "$ENVDIR/terraform.tfstate.d/$WORKSPACE" ]; then no_workspace=1; fi
    if [ "$no_workspace" -eq 1 ]; then
      echo "no terraform workspace $WORKSPACE exists: nothing to destroy, checking AWS only"
    else
      if [ "$yes" -eq 1 ]; then tf_make destroy AUTO_APPROVE=1 || rc=$?; else tf_make destroy || rc=$?; fi
      if [ "$rc" -ne 0 ]; then
        echo "terraform destroy failed (rc=$rc); state file kept" >&2
        leftovers >&2 || true
        exit 1
      fi
      if ! left=$(TF_WORKSPACE="$WORKSPACE" terraform -chdir="$ENVDIR" state list); then
        die "cannot read terraform state after destroy"
      fi
      if [ -n "$left" ]; then echo "state still lists resources: destroy is not complete" >&2; echo "$left" >&2; exit 1; fi
    fi
    lrc=0
    leftovers || lrc=$?
    if [ "$lrc" -eq 1 ]; then echo "AWS still lists billable resources for $CLUSTER: terminate them by hand (see above)" >&2; exit 1; fi
    if [ "$lrc" -ne 0 ]; then echo "destroyed in terraform, but AWS could not be queried to confirm (rc=$lrc): run '$SELF $SHAPE $WORKSPACE leftovers' with working credentials" >&2; exit 3; fi
    mv "$STATE_FILE" "$STATE_FILE.destroyed.$(epoch)" 2>/dev/null || true
    rm -f "$INVENTORY" "$KNOWN_HOSTS" "$OVERRIDES" "$STATE_DIR/bench.env"
    echo "destroyed; terraform state is empty and AWS lists no instances or volumes for $CLUSTER"
    ;;

  *)
    usage >&2
    exit 2
    ;;
esac
