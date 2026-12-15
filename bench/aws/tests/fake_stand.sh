#!/usr/bin/env bash
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
SHAPE=$1
WS=$2
CMD=$3
shift 3

PROJECT=${FAKE_PROJECT:-orch}
STATE_DIR=$ROOT/local/artifacts/aws/$WS
STATE_FILE=$STATE_DIR/stand.env
mkdir -p "$STATE_DIR"

container() {
  case $1 in
    proxy) echo "$PROJECT-proxysql" ;;
    *) echo "$PROJECT-$1" ;;
  esac
}

strip_sudo() { sed 's/sudo -n //g'; }

case $CMD in
  preflight | awscheck | quota | credcheck | arm | inventory | resize | watchdog | placement)
    echo "fake $CMD $*"
    ;;
  up)
    printf 'SHAPE=%s\nWORKSPACE=%s\nUP_AT=%s\nPLACEMENT=dedicated\nPLACEMENT_OK=1\nPROXY=false\n' "$SHAPE" "$WS" "$(date +%s)" > "$STATE_FILE"
    docker ps --format '{{.Names}}' | grep -q "^$PROJECT-source$" || { echo "start the docker stand first: local/up.sh --pair --name $PROJECT" >&2; exit 1; }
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
    echo "fake bench $*"
    ;;
  leftovers | count)
    echo "instances=$(docker ps --format '{{.Names}}' | grep -c "^$PROJECT-" || true) volumes=0"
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
