#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
SHAPE=$1
WS=$2
CMD=$3
shift 3

PROJECT=${FAKE_PROJECT:-orch}
STATE_DIR=${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WS
STATE_FILE=$STATE_DIR/stand.env
mkdir -p "$STATE_DIR"

container() {
  case $1 in
    proxy) echo "$PROJECT-proxysql" ;;
    *) echo "$PROJECT-$1" ;;
  esac
}

strip_sudo() { sed 's/sudo -n //g'; }

printf '%s %s\n' "$CMD" "$*" >> "$STATE_DIR/fake-calls.log"
case ",${FAKE_FAIL:-}," in
  *",$CMD,"*) echo "fake $CMD: failing on request" >&2; exit 1 ;;
esac

case $CMD in
  preflight | awscheck | quota | credcheck | arm | ensure | grace | inventory | resize | watchdog)
    echo "fake $CMD $*"
    ;;
  up)
    printf 'SHAPE=%s\nWORKSPACE=%s\nUP_AT=%s\nPLACEMENT=dedicated\nPLACEMENT_OK=1\nPROXY=false\n' "$SHAPE" "$WS" "$(date +%s)" > "$STATE_FILE"
    docker ps --format '{{.Names}}' | grep -q "^$PROJECT-source$" || { echo "start the docker stand first: local/up.sh --pair --name $PROJECT" >&2; exit 1; }
    ;;
  placement)
    grep -v '^PLACEMENT_REQUESTED=' "$STATE_FILE" > "$STATE_FILE.tmp" || true
    mv "$STATE_FILE.tmp" "$STATE_FILE"
    printf 'PLACEMENT_REQUESTED=%s\n' "$1" >> "$STATE_FILE"
    echo "fake placement $1"
    ;;
  provision)
    echo "fake provision: the docker stand is provisioned by ansible/playbooks/local.yml"
    ;;
  status)
    cat "$STATE_FILE" 2>/dev/null || echo "no state"
    echo "AGE_HOURS=0"
    ;;
  ssh)
    role=$1
    shift
    printf '%s' "$*" | strip_sudo | docker exec -i "$(container "$role")" bash -s
    ;;
  script)
    role=$1
    file=$2
    strip_sudo < "$file" | docker exec -i "$(container "$role")" bash -s
    ;;
  harness)
    script=$1
    shift
    cd "$ROOT"
    export BENCH_TRANSPORT=docker
    export BENCH_ARTIFACTS_ROOT=${BENCH_ARTIFACTS_ROOT:-$STATE_DIR/bench}
    export BENCH_STATE_DIR=${BENCH_STATE_DIR:-$STATE_DIR/bench-state}
    export BENCH_SOURCE_CONTAINER=$PROJECT-source BENCH_REPLICA_CONTAINER=$PROJECT-replica BENCH_CLIENT_CONTAINER=$PROJECT-client BENCH_PROXYSQL_CONTAINER=$PROJECT-proxysql
    export ARTIFACTS=$BENCH_ARTIFACTS_ROOT
    exec bash "bench/$script" "$@"
    ;;
  bench)
    action=$1
    shift
    label=$(printf '%s\n' "$*" | sed -n 's/.*-e bench_drain_label=\([^ ]*\).*/\1/p;s/.*-e bench_run_label=\([^ ]*\).*/\1/p' | head -1)
    collect=1
    case " $* " in *" --skip-tags collect "*) collect=0 ;; esac
    metrics=$ROOT/bench/aws/tests/fake_metrics.sh
    if [ "$collect" -eq 1 ]; then "$metrics" "$SHAPE" "$WS" mark "$label" start; fi
    echo "fake bench $action $label collect=$collect"
    sleep 2
    if [ "$collect" -eq 1 ]; then "$metrics" "$SHAPE" "$WS" mark "$label" end; fi
    ;;
  leftovers | count)
    echo "instances=$(docker ps --format '{{.Names}}' | grep -c "^$PROJECT-" || true) volumes=0"
    if [ "$CMD" = leftovers ] && [ "${FAKE_LEFTOVERS:-0}" = 1 ]; then exit 1; fi
    ;;
  sweep)
    echo "fake sweep"
    ;;
  types)
    echo "src m7i.8xlarge 500 16000 1000"
    ;;
  down)
    rm -f "$STATE_FILE"
    echo "fake down: docker stand left running, the caller stops it"
    ;;
  *)
    echo "fake_stand: unsupported $CMD" >&2
    exit 2
    ;;
esac
