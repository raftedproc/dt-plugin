#!/usr/bin/env bash
set -eu

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PLAYBOOK_DIR=$ROOT/ansible

usage() {
  cat <<'USAGE'
Usage: bench/aws/metrics.sh SHAPE WORKSPACE COMMAND [args]

Inventory: ansible/inventories/aws/WORKSPACE.yml, or the file in CDC_BENCH_INVENTORY.
SSH key: BENCH_SSH_KEY or ANSIBLE_PRIVATE_KEY_FILE. ProxySQL placement: PLACEMENT of
local/artifacts/aws/WORKSPACE/stand.env (CDC_BENCH_PROXYSQL_PLACEMENT overrides).

Commands
  install [ansible args]        install and start exporters, sar and VictoriaMetrics (idempotent)
  check [ansible args]          readiness gate: every target up and fresh, sar files grow; exit 1 otherwise
  mark LABEL start|end          write the bench_run marker on the metrics server now
  export [--server-only] [ansible args]
                                incremental pull of VictoriaMetrics chunks and markers, and the sar files of every node;
                                --server-only skips the node files (they are re-fetched whole each time)
  report LABEL [ansible args]   p50/p95/p99/max of the key series for the marked window
  status                        print the metrics server, the inventory and the artifact directory
USAGE
}

[ $# -ge 3 ] || { usage >&2; exit 2; }
SHAPE=$1
export CDC_BENCH_SHAPE=$SHAPE
WORKSPACE=$2
CMD=$3
shift 3

INVENTORY=${CDC_BENCH_INVENTORY:-$PLAYBOOK_DIR/inventories/aws/$WORKSPACE.yml}
[ -f "$INVENTORY" ] || { echo "inventory not found: $INVENTORY" >&2; exit 2; }

if [ -z "${BENCH_SSH_KEY:-}" ] && [ -n "${ANSIBLE_PRIVATE_KEY_FILE:-}" ]; then export BENCH_SSH_KEY=$ANSIBLE_PRIVATE_KEY_FILE; fi
if [ -n "${BENCH_SSH_KEY:-}" ]; then export ANSIBLE_PRIVATE_KEY_FILE=$BENCH_SSH_KEY; fi
export ANSIBLE_HOST_KEY_CHECKING=False
STATE_ENV=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WORKSPACE/stand.env
PLACEMENT=${CDC_BENCH_PROXYSQL_PLACEMENT:-}
if [ -z "$PLACEMENT" ] && [ -f "$STATE_ENV" ]; then PLACEMENT=$(sed -n 's/^PLACEMENT=//p' "$STATE_ENV" | head -1); fi
PLACEMENT_ARGS=()
if [ -n "$PLACEMENT" ]; then PLACEMENT_ARGS=(-e "proxysql_placement=$PLACEMENT"); fi

metrics_host() {
  ansible-inventory -i "$INVENTORY" --list | python3 -I -c '
import json, sys
inv = json.load(sys.stdin)
for group in ("metrics", "client"):
    hosts = inv.get(group, {}).get("hosts", [])
    if hosts:
        print(hosts[0])
        sys.exit(0)
sys.exit(1)
'
}

playbook() {
  (cd "$PLAYBOOK_DIR" && ansible-playbook -i "$INVENTORY" playbooks/metrics.yml ${PLACEMENT_ARGS[@]+"${PLACEMENT_ARGS[@]}"} "$@")
}

case "$CMD" in
  install)
    playbook --tags install "$@"
    ;;
  check)
    playbook --tags check "$@"
    ;;
  export)
    export_tags='export'
    if [ "${1:-}" = --server-only ]; then export_tags=export_server; shift; fi
    playbook --tags "$export_tags" "$@"
    ;;
  report)
    [ $# -ge 1 ] || { usage >&2; exit 2; }
    LABEL=$1
    shift
    playbook --tags report -e "metrics_label=$LABEL" "$@"
    ;;
  mark)
    [ $# -eq 2 ] || { usage >&2; exit 2; }
    case "$2" in start | end) ;; *) usage >&2; exit 2 ;; esac
    HOST=$(metrics_host) || { echo "no metrics or client host in $INVENTORY" >&2; exit 2; }
    (cd "$PLAYBOOK_DIR" && ansible -i "$INVENTORY" "$HOST" -b -m ansible.builtin.command \
      -a "/usr/local/bin/cdc-metrics mark $1 $2" -o)
    ;;
  status)
    echo "inventory: $INVENTORY"
    echo "proxysql placement: ${PLACEMENT:-default}"
    echo "metrics server: $(metrics_host)"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
