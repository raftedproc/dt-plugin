#!/usr/bin/env bash
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$HERE"
A=${A:-$HERE/artifacts/e4}
F1=${F1:-/var/tmp/branch-fixture/d1g}
FB=${FB:-/var/tmp/branch-fixture/dbig}
P=${P:-/mnt/branch-ssd/mariadb-13.2.2}
LOCK=/mnt/branch-ssd/.measure.lock
ONLY=${ONLY:-}
mkdir -p "$A"

step() {
  local name=$1 rc
  shift
  if [ -n "$ONLY" ] && [[ " $ONLY " != *" $name "* ]]; then return 0; fi
  echo "[$(date +%T)] start $name"
  timeout 7200 flock -o "$LOCK" "$@" > "$A/$name.log" 2>&1
  rc=$?
  echo "[$(date +%T)] end $name rc=$rc free=$(df -h --output=avail /mnt/branch-ssd | tail -1)"
}

step copy-1g bash copy_baseline.sh --src "$F1" --label 1g --img-gib 8 --mb-prefix "$P" --out "$A/copy-1g"
step copy-12g bash copy_baseline.sh --src "$FB" --label 12g --img-gib 30 --mb-prefix "$P" --out "$A/copy-12g"
for fs in btrfs xfs thin; do
  step "delete-$fs" bash delete_reclaim.sh --fs "$fs" --src "$FB" --img-gib 30 --out "$A/delete-$fs"
done
for fs in btrfs xfs thin; do
  for t in 1 2 3; do
    step "chain-$fs-$t" bash depth_chain.sh --fs "$fs" --src "$F1" --img-gib 8 --tag "$t" --out "$A/chain-$fs"
  done
done
for fs in btrfs xfs thin; do
  step "conc-$fs" bash concurrent_raw.sh --fs "$fs" --src "$F1" --img-gib 8 --out "$A/conc-$fs"
done
step bctl-init bash bctl_series.sh init --out "$A/bctl-ssd"
for t in 1 2 3; do
  step "bctl-chain-$t" bash bctl_series.sh chain --tag "$t" --out "$A/bctl-ssd"
done
step bctl-queued-offline bash bctl_series.sh queued --mode offline --out "$A/bctl-ssd"
step bctl-queued-online bash bctl_series.sh queued --mode online --out "$A/bctl-ssd"
step bctl-teardown bash bctl_series.sh teardown
step fixture-24 bash build_scaled_fixture.sh --target-gib 23 --table-size 100000 --datadir "$FB"
step copy-24g bash copy_baseline.sh --src "$FB" --label 24g --img-gib 52 --mb-prefix "$P" --out "$A/copy-24g"
step fixture-47 bash build_scaled_fixture.sh --target-gib 40 --table-size 100000 --datadir "$FB"
step copy-47g bash copy_baseline.sh --src "$FB" --label 47g --img-gib 53 --same-device 0 --mb-prefix "$P" --out "$A/copy-47g"
echo "[$(date +%T)] all done"
