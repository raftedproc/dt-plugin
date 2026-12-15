#!/usr/bin/env bash
set -eu

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PLAYBOOK_DIR=$ROOT/ansible
INVENTORY=$PLAYBOOK_DIR/inventories/aws/hosts.yml
SECRETS=${CDC_BENCH_SECRETS:-$PLAYBOOK_DIR/secrets.yml}
WARN_HOURS=${CDC_BENCH_WARN_HOURS:-6}

usage() {
  cat <<'USAGE'
Usage: bench/aws/stand.sh SHAPE WORKSPACE COMMAND [args]

SHAPE      arm-article | fast-x86 | one-node | build
WORKSPACE  terraform workspace, for example htap-cdc4

Commands
  preflight [--placement P]   checks on the control machine, no AWS calls
  up [--proxy] [--yes]        preflight, terraform plan and apply, inventory, ssh check
  inventory                   rewrite ansible/inventories/aws/hosts.yml from terraform output
  provision [ansible args]    ansible-playbook playbooks/site.yml with the secrets file
  bench ACTION [ansible args] ansible bench role: prepare, live, paced, drain, run
  harness SCRIPT [args]       bench/run_cdc_apply.sh, run_proxysql.sh, run_queries.sh or toggle_series.sh over ssh
  status                      what terraform believes is running and for how long (no AWS calls)
  instances                   aws ec2 describe-instances for the cluster tag (one read-only AWS call)
  down [--yes]                terraform destroy, then check that the state is empty
USAGE
}

[ $# -ge 3 ] || { usage >&2; exit 2; }
SHAPE=$1
WORKSPACE=$2
CMD=$3
shift 3

ENVDIR=$ROOT/terraform/envs/$SHAPE
[ -d "$ENVDIR" ] || { echo "unknown shape: $SHAPE" >&2; exit 2; }
MARK=$ENVDIR/$WORKSPACE.active
TF_MAKE=(make -C "$ROOT/terraform" ENV="$SHAPE" TF_WORKSPACE="$WORKSPACE")

epoch() { date +%s; }

hosts_available() {
  [ -f "$INVENTORY" ] || { echo "no inventory: run '$0 $SHAPE $WORKSPACE inventory' first" >&2; exit 1; }
}

secrets_args() {
  [ -f "$SECRETS" ] || { echo "no secrets file: $SECRETS" >&2; exit 1; }
  printf '%s\n' -e "@$SECRETS"
}

make_inventory() {
  ( cd "$ROOT" && python3 ansible/inventory/from_terraform.py --env "$SHAPE" --workspace "$WORKSPACE" --allow-missing-groups )
  hosts_available
  echo "inventory written to $INVENTORY"
}

host_of() {
  ( cd "$PLAYBOOK_DIR" && ansible-inventory -i "$INVENTORY" --list ) | python3 -c '
import json, sys
data = json.load(sys.stdin)
group = sys.argv[1]
hosts = data.get(group, {}).get("hosts", [])
if not hosts:
    sys.exit(0)
vars_ = data["_meta"]["hostvars"][hosts[0]]
print("%s@%s" % (vars_.get("ansible_user", "ubuntu"), vars_["ansible_host"]))
' "$1"
}

cluster_of() {
  ( cd "$PLAYBOOK_DIR" && ansible-inventory -i "$INVENTORY" --list ) | python3 -c '
import json, sys
print(json.load(sys.stdin)["_meta"]["hostvars"].popitem()[1].get("cluster", ""))
'
}

ansible_run() {
  ( cd "$PLAYBOOK_DIR" && ansible-playbook -i "$INVENTORY" "$@" )
}

case $CMD in
  preflight)
    exec "$HERE/preflight.sh" --shape "$SHAPE" "$@"
    ;;

  up)
    proxy=false
    yes=0
    for a in "$@"; do
      case $a in
        --proxy) proxy=true ;;
        --yes) yes=1 ;;
        *) echo "unknown option $a" >&2; exit 2 ;;
      esac
    done
    "$HERE/preflight.sh" --shape "$SHAPE"
    if [ "$proxy" = true ]; then export TF_VAR_enable_proxy=true; fi
    "${TF_MAKE[@]}" plan
    if [ "$yes" -ne 1 ]; then
      printf 'Apply this plan? It starts billable instances. Type yes: '
      read -r answer
      [ "$answer" = yes ] || { echo "not applied"; exit 1; }
    fi
    "${TF_MAKE[@]}" apply
    printf '%s\n' "$(epoch)" > "$MARK"
    make_inventory
    echo "waiting for ssh"
    ( cd "$PLAYBOOK_DIR" && ansible -i "$INVENTORY" all -m ansible.builtin.wait_for_connection -a 'timeout=300 delay=5' )
    echo "STAND IS RUNNING AND BILLING: destroy it with '$0 $SHAPE $WORKSPACE down'"
    ;;

  inventory)
    make_inventory
    ;;

  provision)
    hosts_available
    secrets=$(secrets_args)
    # shellcheck disable=SC2086
    ansible_run playbooks/site.yml $secrets "$@"
    ;;

  bench)
    hosts_available
    [ $# -ge 1 ] || { echo "bench needs an action" >&2; exit 2; }
    action=$1
    shift
    secrets=$(secrets_args)
    # shellcheck disable=SC2086
    ansible_run playbooks/bench.yml $secrets -e "bench_action=$action" "$@"
    ;;

  harness)
    hosts_available
    [ $# -ge 1 ] || { echo "harness needs a script name" >&2; exit 2; }
    script=$1
    shift
    case $script in
      run_cdc_apply.sh | run_proxysql.sh | run_queries.sh | toggle_series.sh) ;;
      *) echo "unknown harness script: $script" >&2; exit 2 ;;
    esac
    export BENCH_TRANSPORT=ssh
    export BENCH_SSH_HOST_SOURCE BENCH_SSH_HOST_REPLICA BENCH_SSH_HOST_CLIENT BENCH_SSH_HOST_PROXYSQL
    BENCH_SSH_HOST_SOURCE=$(host_of source)
    BENCH_SSH_HOST_REPLICA=$(host_of replica)
    BENCH_SSH_HOST_CLIENT=$(host_of client)
    BENCH_SSH_HOST_PROXYSQL=$(host_of proxy)
    if [ -z "$BENCH_SSH_HOST_PROXYSQL" ]; then
      case ${CDC_BENCH_PROXYSQL_PLACEMENT:-client} in
        source) BENCH_SSH_HOST_PROXYSQL=$BENCH_SSH_HOST_SOURCE ;;
        *) BENCH_SSH_HOST_PROXYSQL=$BENCH_SSH_HOST_CLIENT ;;
      esac
    fi
    export BENCH_SOURCE_CONTAINER=source BENCH_REPLICA_CONTAINER=replica BENCH_CLIENT_CONTAINER=client BENCH_PROXYSQL_CONTAINER=proxysql
    cluster=$(cluster_of)
    base=$ROOT/local/artifacts/aws/${cluster:-$WORKSPACE}
    export BENCH_ARTIFACTS_ROOT=${BENCH_ARTIFACTS_ROOT:-$base/bench}
    export BENCH_STATE_DIR=${BENCH_STATE_DIR:-$base/bench-state}
    envfile=$base/bench.env
    mkdir -p "$base"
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

  status)
    if [ -f "$MARK" ]; then
      started=$(cat "$MARK")
      hours=$(( ($(epoch) - started) / 3600 ))
      echo "marked active since $(date -r "$started" 2>/dev/null || date -d "@$started"), about ${hours} h ago"
      if [ "$hours" -ge "$WARN_HOURS" ]; then echo "WARNING: running for ${hours} h, destroy it if the measurements are done"; fi
    else
      echo "no active marker for $SHAPE/$WORKSPACE on this machine"
    fi
    "${TF_MAKE[@]}" output 2>/dev/null || echo "no terraform state for this workspace on this machine"
    ;;

  instances)
    command -v aws >/dev/null || { echo "aws cli is not installed" >&2; exit 1; }
    cluster=$(sed -n 's/^cluster *= *"\(.*\)"/\1/p' "$ENVDIR/terraform.tfvars")
    aws ec2 describe-instances --filters "Name=tag:cluster,Values=$cluster" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
      --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name,LaunchTime,Tags[?Key==`Name`]|[0].Value]' --output table
    ;;

  down)
    yes=0
    for a in "$@"; do
      case $a in
        --yes) yes=1 ;;
        *) echo "unknown option $a" >&2; exit 2 ;;
      esac
    done
    if [ "$yes" -eq 1 ]; then "${TF_MAKE[@]}" destroy AUTO_APPROVE=1; else "${TF_MAKE[@]}" destroy; fi
    left=$(TF_WORKSPACE=$WORKSPACE terraform -chdir="$ENVDIR" state list 2>/dev/null | wc -l | tr -d ' ')
    if [ "$left" != 0 ]; then echo "state still lists $left resources: destroy is not complete" >&2; exit 1; fi
    rm -f "$MARK" "$INVENTORY"
    echo "destroyed; state is empty. Check '$0 $SHAPE $WORKSPACE instances' once to see that nothing is left in the account."
    ;;

  *)
    usage >&2
    exit 2
    ;;
esac
