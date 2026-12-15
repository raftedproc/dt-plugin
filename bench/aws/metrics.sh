#!/usr/bin/env bash
set -eu

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
PLAYBOOK_DIR=$ROOT/ansible

usage() {
  cat <<'USAGE'
Usage: bench/aws/metrics.sh SHAPE WORKSPACE COMMAND [args]

Inventory: ansible/inventories/aws/SHAPE-WORKSPACE.yml, or the file in
CDC_BENCH_INVENTORY.

Commands
  install [ansible args]        install and start exporters, sar and VictoriaMetrics (idempotent)
  check [ansible args]          readiness gate: every target up and fresh, sar files grow; exit 1 otherwise
  mark LABEL start|end          write the bench_run marker on the metrics server now
  export [ansible args]         incremental pull of VictoriaMetrics chunks, markers and sar files
  report LABEL [ansible args]   p50/p95/p99/max of the key series for the marked window
  status                        print the metrics server, the inventory and the artifact directory
USAGE
}

[ $# -ge 3 ] || { usage >&2; exit 2; }
SHAPE=$1
WORKSPACE=$2
CMD=$3
shift 3

INVENTORY=${CDC_BENCH_INVENTORY:-$PLAYBOOK_DIR/inventories/aws/$SHAPE-$WORKSPACE.yml}
[ -f "$INVENTORY" ] || { echo "inventory not found: $INVENTORY" >&2; exit 2; }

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
  (cd "$PLAYBOOK_DIR" && ansible-playbook -i "$INVENTORY" playbooks/metrics.yml "$@")
}

case "$CMD" in
  install)
    playbook --tags install "$@"
    ;;
  check)
    playbook --tags check "$@"
    ;;
  export)
    playbook --tags export "$@"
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
    echo "metrics server: $(metrics_host)"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
