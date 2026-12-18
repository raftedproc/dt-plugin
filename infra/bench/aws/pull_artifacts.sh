#!/usr/bin/env bash
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
MAC=${BENCH_CONTROL_HOST:-aws-mac}
WS=${1:?usage: pull_artifacts.sh WORKSPACE}
dest="${CDC_BENCH_STATE_ROOT:-$ROOT/local/artifacts/aws}/$WS"
mkdir -p "$dest"
rsync -a --exclude watchdog.pid --exclude bench.env --exclude 'bench.env.*' \
  "$MAC:${BENCH_CONTROL_DIR:-Projects/dt-plugin/infra}/local/artifacts/aws/$WS/" "$dest/"
printf 'pulled %s to %s: %s\n' "$WS" "$dest" "$(du -sh "$dest" | cut -f1)"
