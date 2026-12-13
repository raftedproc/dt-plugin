#!/usr/bin/env bash
# Stop the homelab stand. Volumes and images are kept unless asked otherwise.
set -euo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VOLUMES=0
PURGE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --volumes) VOLUMES=1 ;;
    --purge) VOLUMES=1; PURGE=1 ;;
    --context) shift; export DOCKER_CONTEXT=${1:?--context needs a name} ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
DOCKER=(docker)
if [ -n "${DOCKER_CONTEXT:-}" ]; then DOCKER=(docker --context "$DOCKER_CONTEXT"); fi
cd "$DIR"
COMPOSE=("${DOCKER[@]}" compose -f compose.yaml)
if [ "$VOLUMES" -eq 1 ]; then
  "${COMPOSE[@]}" down --volumes --remove-orphans
else
  "${COMPOSE[@]}" down --remove-orphans
fi
if [ "$PURGE" -eq 1 ]; then
  "${DOCKER[@]}" image rm -f cdc-bench/mariadb:13.2.1 cdc-bench/mariadb:13.2.1-duckdb cdc-bench/mariadb-analytics:13.2.1 cdc-bench/client:local 2>/dev/null || true
fi
echo 'local stand stopped'
